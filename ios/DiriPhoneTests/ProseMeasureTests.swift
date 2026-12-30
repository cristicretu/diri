import UIKit
import XCTest
@testable import DiriPhone

/// The chat measures replies without text views; the text views that show
/// them must come out the same height, or turns overlap or leave gaps.
@MainActor
final class ProseMeasureTests: XCTestCase {
    private let reply = """
    The duplicate receipts came from the retry, not the webhook. `sendReceipt` now passes the order id as the key.

    - **One key per receipt.** A second attempt is the same message.
    - **Retry only on refusal.** A timeout is checked 30 seconds later.

    ### What I left alone

    The 212 customers who already got two copies, a very long word: supercalifragilisticexpialidocious_and_then_some.
    """

    private func viewHeight(_ text: NSAttributedString, _ width: CGFloat) -> CGFloat {
        let view = ProseText()
        view.attributedText = text
        return ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }

    func testMeasuredHeightsMatchTheTextView() {
        let blocks = MarkdownBlock.parse(reply)
        for part in ProsePart.split(blocks) {
            let set = SetPart.of(part)
            for width in [180, 320, 361, 610] as [CGFloat] {
                switch part {
                case .text: XCTAssertEqual(set.height(width), viewHeight(set.text, width), "text at \(width)")
                case .quote: XCTAssertEqual(set.height(width), viewHeight(set.text, width - Odin.pt(14)), "quote at \(width)")
                default: break
                }
            }
        }
    }

    /// A table with lists in its cells: every cell measures as its view
    /// lays it out, at several text sizes, and its column fits its widest line.
    func testTableCellListsMeasureAsDrawn() {
        let saved = Odin.scale
        defer { Odin.scale = saved }
        let table = TableCellTests.sample + "| Two | a<br/>b <ol start=\"9\"><li>x</li><li>y<ul><li>deeper, and long enough to wrap in its column</li></ul></li></ol> |\n"
            + "| כלל | <ul><li>שלום עולם</li><li>עוד שורה</li></ul> |\n"
        for scale in [1.0, 1.2, 1.6] as [CGFloat] {
            Odin.scale = scale
            guard let part = ProsePart.split(MarkdownBlock.parse(table)).first, case .table = part else { return XCTFail("no table") }
            let set = SetPart.of(part)
            for row in set.cells {
                for (cell, width) in zip(row, set.columns) {
                    XCTAssertEqual(Measure.size(cell, width: width).height, viewHeight(cell, width), "\(cell.string) at \(scale)")
                }
            }
            // A column is as wide as an indented item's line, so it does not wrap.
            let short = Prose.cell(MarkdownBlock.cell("<ul><li>short</li><li>items</li></ul>"), weight: .regular)
            XCTAssertEqual(Measure.size(short, width: Prose.naturalWidth(short) + 2).height,
                           Measure.size(short, width: 10_000).height, "at \(scale)")
        }
    }

    /// A copy of a cell gives each item's text on its own line, without
    /// markers or tags; the markers are drawn.
    func testTableCellListCopiesItsText() {
        let cell = Prose.cell(TableCellTests.cells(TableCellTests.sample)[3], weight: .regular)
        XCTAssertEqual(cell.string, "Before:\nA change fires no x/update, so a sweep is needed.\nOne change fires several.\nafter")
        var markers: [String] = []
        cell.enumerateAttribute(.cellMarker, in: NSRange(location: 0, length: cell.length)) { value, _, _ in
            if let value = value as? String { markers.append(value) }
        }
        XCTAssertEqual(markers, ["•", "•"])
    }

    /// An item that starts with code is one chip, padded only after its last letter.
    func testTableCellItemStartingWithCodeIsOneChip() {
        let cell = Prose.cell(MarkdownBlock.cell("<ul><li>`charge.refunded`</li></ul>"), weight: .regular)
        var kerned: [Int] = []
        cell.enumerateAttribute(.kern, in: NSRange(location: 0, length: cell.length)) { value, range, _ in
            if value != nil { kerned.append(range.location) }
        }
        XCTAssertEqual(kerned, [cell.length - 1])
    }

    /// Markers sit in the gutter before the text: on the left, or on the
    /// right when the cell reads right to left.
    func testTableCellMarkersAreDrawnBesideTheText() {
        func ink(_ markdown: String, in side: (CGFloat) -> CGRect) -> Bool {
            let view = ProseText()
            view.attributedText = Prose.cell(MarkdownBlock.cell(markdown), weight: .regular)
            view.frame = CGRect(x: 0, y: 0, width: 200, height: viewHeight(view.attributedText, 200))
            view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { view.layer.render(in: $0.cgContext) }
            guard let data = image.cgImage?.dataProvider?.data, let bytes = CFDataGetBytePtr(data), let cg = image.cgImage else { return false }
            let rect = side(view.bounds.width).applying(CGAffineTransform(scaleX: image.scale, y: image.scale))
            for y in Int(rect.minY) ..< min(cg.height, Int(rect.maxY)) {
                for x in Int(rect.minX) ..< min(cg.width, Int(rect.maxX)) where bytes[y * cg.bytesPerRow + x * 4 + 3] > 0 { return true }
            }
            return false
        }
        let gutter = Prose.cellGutter, line = Odin.pt(18)
        XCTAssertTrue(ink("<ul><li>left</li></ul>") { _ in CGRect(x: 0, y: 0, width: gutter, height: line) })
        XCTAssertTrue(ink("<ol><li>שלום</li></ol>") { width in CGRect(x: width - gutter, y: 0, width: gutter, height: line) })
        XCTAssertFalse(ink("<ol><li>שלום</li></ol>") { _ in CGRect(x: 0, y: 0, width: gutter, height: line) })
        // Three-digit numbers widen the gutter so the marker does not overlap text.
        let wide = Prose.cell(MarkdownBlock.cell("<ol start=\"100\"><li>hundred</li></ol>"), weight: .regular)
        let style = wide.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let markerWidth = ("100." as NSString).size(withAttributes: [.font: Odin.font(13)]).width
        XCTAssertGreaterThan(style?.headIndent ?? 0, markerWidth)
        XCTAssertEqual(Measure.size(wide, width: Prose.naturalWidth(wide) + 2).height,
                       Measure.size(wide, width: 10_000).height)
    }

    func testAPartIsSetOnce() {
        let part = ProsePart.split(MarkdownBlock.parse("Hello `there`")).first!
        XCTAssertTrue(SetPart.of(part) === SetPart.of(part))
    }

    func testCodeKeepsItsNaturalSize() {
        let part = ProsePart.code(language: "swift", "let page = rows.prefix(40)\nreturn page")
        let set = SetPart.of(part)
        let view = ProseText()
        view.attributedText = set.text
        let size = view.sizeThatFits(CGSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude))
        XCTAssertEqual(set.natural.height, ceil(size.height))
        XCTAssertEqual(set.natural.width, ceil(size.width))
    }

    // MARK: - Wrapping code

    private let tricky = "Subject: a line long enough to need wrapping on any phone held upright, and a few more words after that\n\n"
        + "\ttab, café, naïve, déjà vu, Ærøskøbing\n全角の文字も折り返します。全角の文字も折り返します。全角の文字も折り返します。\n"
        + "supercalifragilisticexpialidocious_and_then_some_more_words_without_any_space_at_all_to_break_on\n\n"
        + (0 ..< 500).map { "word\($0)" }.joined(separator: " ")

    private func message(_ id: String, _ text: String) throws -> ChatMessage {
        let json = try JSONSerialization.data(withJSONObject: ["id": id, "role": "agent", "text": text, "startedAt": 1000, "state": "done"])
        return try JSONDecoder().decode(ChatMessage.self, from: json)
    }

    private func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        view.subviews.flatMap { (($0 as? T).map { [$0] } ?? []) + views(type, in: $0) }
    }

    private func wrapButton(_ view: UIView) -> OdinButton? {
        views(OdinButton.self, in: view).first { $0.accessibilityIdentifier == "code-wrap" }
    }

    func testWrappedCodeHeightMatchesTheTextView() {
        for source in [tricky, tricky + "\n", "one\n\n\nfour"] {
            let set = SetPart.of(.code(language: "text", source))
            for width in [200, 320, 361, 402, 640] as [CGFloat] {
                let wrap = set.wrap(width)
                if source.hasSuffix("\n") {
                    // A last empty line gets a row of its own (and a number), so
                    // nothing is cut off.
                    XCTAssertGreaterThanOrEqual(wrap.height, viewHeight(set.text, wrap.width), "text at \(width)")
                } else {
                    XCTAssertEqual(wrap.height, viewHeight(set.text, wrap.width), "text at \(width)")
                }
                // A block whose lines all fit looks as it would unwrapped.
                let body = set.overflows(width) ? wrap.height : set.natural.height
                XCTAssertEqual(set.height(width, wrapped: true), Odin.pt(34) + body + Odin.pt(26))
                XCTAssertEqual(wrap.width + wrap.gutter, width - Odin.pt(14) * 2, accuracy: 0.01, "fills the block")
            }
        }
    }

    func testLineNumbersSitOnFirstRows() {
        for source in [tricky, tricky + "\n"] {
            let set = SetPart.of(.code(language: "text", source)), wrap = set.wrap(320)
            let lines = source.components(separatedBy: "\n")
            XCTAssertEqual(wrap.numbers.string, (1 ... lines.count).map(String.init).joined(separator: "\n"))
            let code = ProseText(), numbers = ProseText()
            code.frame = CGRect(x: 0, y: 0, width: wrap.width, height: wrap.height)
            code.attributedText = set.text
            numbers.frame = CGRect(x: 0, y: 0, width: wrap.gutter - Odin.pt(12), height: wrap.height)
            numbers.attributedText = wrap.numbers
            var codeAt = 0, numberAt = 0
            for (index, line) in lines.enumerated() {
                let row = codeAt < set.text.length
                    ? code.layoutManager.lineFragmentRect(forGlyphAt: code.layoutManager.glyphIndexForCharacter(at: codeAt), effectiveRange: nil).minY
                    : code.layoutManager.extraLineFragmentRect.minY
                let number = numbers.layoutManager.lineFragmentRect(forGlyphAt: numbers.layoutManager.glyphIndexForCharacter(at: numberAt), effectiveRange: nil).minY
                XCTAssertEqual(number, row, "line \(index + 1)")
                codeAt += (line as NSString).length + 1
                numberAt += String(index + 1).utf16.count + 1
            }
            XCTAssertGreaterThan(wrap.height, CGFloat(lines.count) * Odin.pt(18), "some lines take more than one row")
        }
    }

    func testWrappingBreaksBetweenWords() {
        let set = SetPart.of(.code(language: "text", tricky)), wrap = set.wrap(320)
        let view = ProseText()
        view.frame = CGRect(x: 0, y: 0, width: wrap.width, height: wrap.height)
        view.attributedText = set.text
        let text = set.text.string as NSString, layout = view.layoutManager
        var rows = 0
        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { _, _, _, glyphs, _ in
            let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            guard range.upperBound < text.length, text.character(at: range.upperBound - 1) != 10 else { return }
            rows += 1
            let row = text.substring(with: range)
            // A word that does not fit alone, and Japanese, which breaks
            // between any two characters, are the only rows cut mid-word.
            XCTAssertTrue(row.hasSuffix(" ") || !row.contains(" ") || row.contains("字"), "row ends inside a word: \(row)")
        }
        XCTAssertGreaterThan(rows, 10)
    }

    func testEachBlockWrapsOnItsOwn() throws {
        let draft = "```text\n\(tricky)\n```"
        let text = "\(draft)\n\nBetween.\n\n\(draft)"
        let shape = AgentTurn.Shape(try message("m_each", text), blocks: MarkdownBlock.parse(text))
        XCTAssertEqual(shape.parts.count, 3)
        XCTAssertTrue(shape.parts[0] === shape.parts[2], "the same code is set once")
        XCTAssertNotEqual(shape.keys[0], shape.keys[2])
        XCTAssertNil(shape.keys[1])
        let other = AgentTurn.Shape(try message("m_each_other", draft), blocks: MarkdownBlock.parse(draft))
        XCTAssertNotEqual(other.keys[0], shape.keys[0], "nor does the same code in another reply")

        // Long lines wrap until the reader turns that off.
        XCTAssertTrue(CodeWrap.isOn(shape.keys[0]))
        XCTAssertFalse(CodeWrap.isOn(nil), "outside a chat nothing wraps")
        let first = shape.height(0, 361), last = shape.height(2, 361)
        XCTAssertEqual(first, shape.parts[0].height(361, wrapped: true))
        CodeWrap.toggle(try XCTUnwrap(shape.keys[0]))
        defer { CodeWrap.toggle(shape.keys[0]!) }
        XCTAssertLessThan(shape.height(0, 361), first)
        XCTAssertEqual(shape.height(0, 361), shape.parts[0].height(361))
        XCTAssertEqual(shape.height(2, 361), last)
        XCTAssertEqual(other.height(0, 361), last)

        // While the reply streams, a block keeps its name, and so its state.
        let partial = String(text.prefix(draft.count + 30))
        let streaming = AgentTurn.Shape(try message("m_each", partial), blocks: MarkdownBlock.parse(partial))
        XCTAssertEqual(streaming.keys.first, shape.keys[0])
        XCTAssertFalse(CodeWrap.isOn(streaming.keys[0]))
    }

    func testAReusedTurnFollowsItsBlock() throws {
        let draft = "```text\n\(tricky)\n```"
        let wrapped = try message("m_reuse_a", draft), plain = try message("m_reuse_b", draft)
        let a = AgentTurn.Shape(wrapped, blocks: MarkdownBlock.parse(draft)), b = AgentTurn.Shape(plain, blocks: MarkdownBlock.parse(draft))
        CodeWrap.toggle(try XCTUnwrap(b.keys[0]))
        defer { CodeWrap.toggle(b.keys[0]!) }
        let turn = AgentTurn()
        func show(_ message: ChatMessage, _ shape: AgentTurn.Shape) throws -> CodeView {
            turn.set(ChatStore.Entry(message: message, blocks: MarkdownBlock.parse(draft)), shape: shape, session: nil, live: false, open: false)
            turn.frame = CGRect(x: 0, y: 0, width: 361, height: AgentTurn.height(shape, open: false, 361))
            turn.layoutIfNeeded()
            let view = try XCTUnwrap(views(CodeView.self, in: turn).first)
            view.layoutIfNeeded()
            return view
        }
        let first = try show(wrapped, a)
        XCTAssertEqual(first.bounds.height, a.parts[0].height(361, wrapped: true))
        XCTAssertEqual(first.height(361), first.bounds.height)
        XCTAssertEqual(wrapButton(first)?.isSelected, true)
        let second = try show(plain, b)
        XCTAssertTrue(first === second, "the same view, showing the same code")
        XCTAssertEqual(second.bounds.height, b.parts[0].height(361))
        XCTAssertEqual(wrapButton(second)?.isSelected, false)
        XCTAssertEqual(wrapButton(second)?.isHidden, false, "a long line offers it")
        XCTAssertEqual(try show(wrapped, a).bounds.height, a.parts[0].height(361, wrapped: true), "and back")
    }

    func testAPartGivenAwayIsAsGoodAsNew() throws {
        let draft = "Some words.\n\n```text\n\(tricky)\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |"
        let shape = AgentTurn.Shape(try message("m_given", draft), blocks: MarkdownBlock.parse(draft))
        func show(_ turn: AgentTurn) throws {
            turn.set(ChatStore.Entry(message: try message("m_given", draft), blocks: MarkdownBlock.parse(draft)), shape: shape, session: nil, live: false, open: false)
            turn.frame = CGRect(x: 0, y: 0, width: 361, height: AgentTurn.height(shape, open: false, 361))
            turn.layoutIfNeeded()
        }
        let first = AgentTurn(), next = AgentTurn()
        try show(first)
        let code = try XCTUnwrap(views(CodeView.self, in: first).first)
        views(UIScrollView.self, in: code).first { !($0 is UITextView) }?.contentOffset.x = 40
        let texts = views(ProseText.self, in: first).filter(\.isSelectable)
        texts.forEach { $0.selectedRange = NSRange(location: 0, length: 1) }
        first.giveParts()
        XCTAssertTrue(views(ProseText.self, in: first).isEmpty)
        try show(next)
        XCTAssertTrue(views(CodeView.self, in: next).first === code, "the view is used again")
        XCTAssertEqual(views(UIScrollView.self, in: code).first { !($0 is UITextView) }?.contentOffset, .zero)
        XCTAssertEqual(texts.map(\.selectedRange.length), texts.map { _ in 0 }, "nothing of it is still selected")
        XCTAssertEqual(views(ProseText.self, in: next).filter(\.isSelectable).map(\.text), texts.map(\.text))
    }

    func testATextHiddenInAMessageIsSeenInAReply() {
        let hidden = ProseText()
        hidden.isHidden = true
        SpareParts.keep(hidden)
        let next = SpareParts.take { ProseText() }
        XCTAssertTrue(next === hidden, "the last one kept is the next one used")
        XCTAssertFalse(next.isHidden)
    }

    /// An agent that asked no longer counts as working, so its reply is not live.
    func testAReplySaysItWaitsForYou() throws {
        func session(_ status: String) throws -> SessionRecord {
            try JSONDecoder().decode(SessionRecord.self, from: Data(#"{"id":"s","kind":{"claudeCode":{}},"cwd":"/r","projectID":"/r","title":"t","status":\#(status),"pinned":false,"activity":"Running tests","createdAt":1,"updatedAt":2}"#.utf8))
        }
        let turn = AgentTurn()
        func said(_ state: String, _ status: String) throws -> String {
            let session = try session(status)
            var message = ChatMessage(id: "m_waits", role: "agent", text: "Next I need the table.")
            message.state = state
            message.startedAt = (Date().timeIntervalSince1970 - 125) * 1000
            message.steps = [ChatMessage.Step(label: "Read a")]
            let blocks = MarkdownBlock.parse(message.text)
            turn.set(ChatStore.Entry(message: message, blocks: blocks), shape: AgentTurn.Shape(message, blocks: blocks), session: session, live: session.attention == .working, open: false)
            return try XCTUnwrap(views(OdinButton.self, in: turn).first { $0.accessibilityIdentifier == "turn-steps" }?.accessibilityLabel)
        }
        XCTAssertTrue(try said("streaming", #"{"working":{}}"#).hasPrefix("Running tests, 2m"))
        for need in ["permission", "question"] {
            XCTAssertTrue(try said("streaming", #"{"needsInput":{"_0":"\#(need)"}}"#).hasPrefix("Waiting for you, 2m"), need)
        }
        XCTAssertTrue(try said("streaming", #"{"working":{}}"#).hasPrefix("Running tests, 2m"), "answered")
        XCTAssertEqual(try said("done", #"{"needsInput":{"_0":"question"}}"#), "Worked, 1 step", "a finished reply waits for nobody")
    }

    func testStepsHaveLinesOnlyOnceOpen() throws {
        func shown(_ id: String, _ steps: [String], open: Bool, in turn: AgentTurn) {
            var message = ChatMessage(id: id, role: "agent", text: "Done.")
            message.steps = steps.map { ChatMessage.Step(label: $0) }
            let shape = AgentTurn.Shape(message, blocks: MarkdownBlock.parse(message.text))
            turn.set(ChatStore.Entry(message: message, blocks: MarkdownBlock.parse(message.text)), shape: shape, session: nil, live: false, open: open)
            turn.frame = CGRect(x: 0, y: 0, width: 340, height: AgentTurn.height(shape, open: open, 340))
            turn.layoutIfNeeded()
        }
        func lines(_ turn: AgentTurn) -> [String] {
            views(StepsView.self, in: turn).flatMap { views(UILabel.self, in: $0) }.compactMap(\.text).filter { !$0.isEmpty }
        }
        let turn = AgentTurn()
        shown("m_one", ["Read a", "Read b"], open: false, in: turn)
        XCTAssertEqual(lines(turn), [])
        let toggle = try XCTUnwrap(views(OdinButton.self, in: turn).first { $0.accessibilityIdentifier == "turn-steps" })
        toggle.onTap?()
        XCTAssertEqual(lines(turn), ["Read a", "Read b"])
        toggle.onTap?()
        shown("m_one", ["Read a", "Read b", "Run c"], open: false, in: turn)
        XCTAssertEqual(lines(turn), ["Read a", "Read b", "Run c"], "still folding away")
        shown("m_two", ["Edit d"], open: false, in: turn)
        XCTAssertEqual(lines(turn), [], "nothing of the turn before")
        toggle.onTap?()
        XCTAssertEqual(lines(turn), ["Edit d"])
        shown("m_three", ["Run e", "Run f"], open: true, in: turn)
        XCTAssertEqual(lines(turn), ["Run e", "Run f"])
    }

    func testShortCodeDoesNotOfferWrap() throws {
        for (id, draft) in [("m_short", "```sh\npnpm test\n```"), ("m_fits", "```sh\npnpm install\n\npnpm test\npnpm build\n```")] {
            let shape = AgentTurn.Shape(try message(id, draft), blocks: MarkdownBlock.parse(draft))
            XCTAssertTrue(CodeWrap.isOn(shape.keys[0]))
            let view = CodeView()
            view.set(shape.parts[0])
            view.key = shape.keys[0]
            view.frame = CGRect(x: 0, y: 0, width: 361, height: view.height(361))
            view.layoutIfNeeded()
            XCTAssertEqual(wrapButton(view)?.isHidden, true, id)
            // Every line fits: it looks as it would unwrapped, with no numbers.
            XCTAssertEqual(view.height(361), shape.parts[0].height(361), id)
            XCTAssertEqual(views(ProseText.self, in: view).filter { !$0.isHidden }.count, 1, id)
        }
    }

    func testALoneLineHasNoNumber() throws {
        let line = (0 ..< 60).map { "word\($0)" }.joined(separator: " ")
        let shape = AgentTurn.Shape(try message("m_lone", "```sh\n\(line)\n```"), blocks: MarkdownBlock.parse("```sh\n\(line)\n```"))
        let set = shape.parts[0], wrap = set.wrap(361)
        XCTAssertTrue(set.overflows(361))
        XCTAssertEqual(wrap.gutter, 0)
        XCTAssertEqual(wrap.numbers.length, 0)
        XCTAssertEqual(wrap.width, 361 - Odin.pt(14) * 2, accuracy: 0.01, "the text takes the whole block")
        XCTAssertEqual(wrap.height, viewHeight(set.text, wrap.width))
        let view = CodeView()
        view.set(set)
        view.key = shape.keys[0]
        view.frame = CGRect(x: 0, y: 0, width: 361, height: view.height(361))
        view.layoutIfNeeded()
        XCTAssertEqual(wrapButton(view)?.isSelected, true)
        XCTAssertEqual(wrapButton(view)?.isHidden, false)
        XCTAssertEqual(views(ProseText.self, in: view).filter { !$0.isHidden }.count, 1, "no numbers")
        XCTAssertGreaterThan(view.height(361), set.height(361), "wrapped onto more rows")
    }

    func testCopiesAreTheOriginalText() throws {
        let source = tricky + "\n\nlast"
        let shape = AgentTurn.Shape(try message("m_copy", "```text\n\(source)\n```"), blocks: MarkdownBlock.parse("```text\n\(source)\n```"))
        XCTAssertEqual(shape.parts[0].text.string, source)
        let view = CodeView()
        view.set(shape.parts[0])
        view.key = shape.keys[0]
        view.frame = CGRect(x: 0, y: 0, width: 320, height: view.height(320))
        view.layoutIfNeeded()

        let copy = try XCTUnwrap(views(OdinButton.self, in: view).first { $0.title(for: .normal) == "Copy" })
        copy.sendActions(for: .touchUpInside)
        XCTAssertEqual(UIPasteboard.general.string, source)

        let texts = views(ProseText.self, in: view)
        let code = try XCTUnwrap(texts.first { $0.isSelectable }), numbers = try XCTUnwrap(texts.first { !$0.isSelectable })
        XCTAssertEqual(texts.count, 2)
        XCTAssertTrue(numbers.accessibilityElementsHidden, "VoiceOver does not read the numbers")
        XCTAssertFalse(numbers.isUserInteractionEnabled, "nor can they be selected")
        // A selection from inside the first line, across its wrapped rows and
        // the blank line, into the tab line.
        let whole = source as NSString
        for range in [NSRange(location: 0, length: whole.length), NSRange(location: 20, length: 140)] {
            code.selectedRange = range
            code.copy(nil)
            XCTAssertEqual(UIPasteboard.general.string, whole.substring(with: range))
        }
    }
}
