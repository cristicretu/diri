@testable import DiriPhone
import XCTest

/// Lists and line breaks written as inline HTML in table cells (MarkdownBlock.cell).
final class TableCellTests: XCTestCase {
    static let sample = """
    | Area | Rules |
    |---|---|
    | Sync | Before: <UL> <li>A change fires no `x/update`, so a sweep is **needed**.</li>  \t<li>One change fires several.</li></ul> after |

    """

    /// A cell as it reads: a line per line, each item with its marker and
    /// two spaces a level, code in backticks.
    static func lines(_ cell: AttributedString) -> String {
        var out = ""
        for run in cell.runs {
            if let marker = run[CellMarker.self] {
                out += String(repeating: "  ", count: max(0, (run[CellLevel.self] ?? 0) - 1)) + (marker.isEmpty ? "" : marker + " ")
            }
            let words = String(cell[run.range].characters)
            out += run.inlinePresentationIntent?.contains(.code) == true ? "`\(words)`" : words
        }
        return out
    }

    static func cells(_ markdown: String) -> [AttributedString] {
        MarkdownBlock.parse(markdown).flatMap { block -> [AttributedString] in
            guard case let .table(header, rows) = block else { return [] }
            return header + rows.flatMap { $0 }
        }
    }

    private func cell(_ text: String) -> String {
        let all = Self.cells("| A | B |\n|---|---|\n| x | \(text) |\n")
        return all.count > 3 ? Self.lines(all[3]) : "<no cell>"
    }

    func testListsAndBreaksInACell() {
        XCTAssertEqual(Self.lines(Self.cells(Self.sample)[3]),
                       "Before:\n• A change fires no `x/update`, so a sweep is needed.\n• One change fires several.\nafter")
        XCTAssertTrue(Self.cells(Self.sample)[3].runs.contains {
            $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true && String(Self.cells(Self.sample)[3][$0.range].characters) == "needed"
        }, "bold inside an item")

        let cases: [(String, String)] = [
            ("<ul><li>a</li><li>b</li></ul>", "• a\n• b"),
            ("<ol><li>one</li><li>two</li></ol>", "1. one\n2. two"),
            ("<OL START=\"3\"><li>c</li><li>d</li></OL>", "3. c\n4. d"),
            ("<ol start=7><li>g</li></ol>", "7. g"),
            ("<ol start=\"x\"><li>a</li></ol>", "1. a"),
            ("<ul><li>a<ul><li>b</li></ul>c</li><li>d</li></ul>", "• a\n  • b\nc\n• d"),
            ("<ul><li>1<ul><li>2<ul><li>3<ul><li>4</li></ul></li></ul></li></ul></li></ul>", "• 1\n  • 2\n    • 3\n    • 4"),
            ("<ol><li>1<ul><li>2<ol><li>3<ul><li>4</li></ul></li><li>5</li></ol></li></ul></li></ol>", "1. 1\n  • 2\n    1. 3\n    • 4\n    2. 5"),
            ("<ul><li>1<ul><li>2<ul><li>3<ol start=\"5\"><li>4</li><li>5</li></ol></li></ul></li></ul></li></ul>", "• 1\n  • 2\n    • 3\n    5. 4\n    6. 5"),
            ("<li>hello</li> world", "• hello world"),
            ("<li>hello </li>world", "• hello world"),
            ("<li>hello</li>world", "• helloworld"),
            ("a</li> b", "a b"),
            ("<li>stray</li>", "• stray"),
            ("<ul><li>open item", "• open item"),
            ("<ul><li></li></ul>", "• \u{200B}"),
            ("</ul>text", "text"),
            ("<ul><li>a</li></ul><ul><li>b</li></ul>", "• a\n• b"),
            ("<li>[docs](https://x.example) and *it*</li>", "• docs and it"),
            ("a<br>b<BR/>c<br />d</br>e", "a\nb\nc\nd\ne"),
            ("a <br> b<br>", "a\nb"),
            ("<ul><li>a</li></ul><br>after", "• a\n\nafter"),
            ("<ul class=\"x\"><li data-a=\"1\">a</li></ul>", "• a"),
            // Left alone: code, escapes, other tags and angle brackets.
            ("`<ul><li>x</li></ul>` and ``a <br> b``", "`<ul><li>x</li></ul>` and `a <br> b`"),
            ("\\<br> stays", "<br> stays"),
            ("Vec<T> and a < b, <div>x</div>, <li", "Vec<T> and a < b, <div>x</div>, <li"),
            ("<br/ >, <ul/>, </li x>", "\n, <ul/>, </li x>"),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(cell(text), expected, text)
        }
    }

    func testOutsideATableTagsStayText() {
        let blocks = MarkdownBlock.parse("a<br>b <ul><li>c</li></ul>")
        guard case let .paragraph(text)? = blocks.first else { return XCTFail("\(blocks)") }
        XCTAssertEqual(String(text.characters), "a<br>b <ul><li>c</li></ul>")
        XCTAssertFalse(text.runs.contains { $0[CellMarker.self] != nil })
    }

    /// Every prefix of a streaming reply parses, never shows part of a tag,
    /// and a cell that has become a list stays one.
    func testEveryStreamingPrefix() {
        let text = Self.sample + "| Two | a<br/>b <ol start=\"2\"><li>x</li><li>y</li></ol> |\n"
        var items = 0
        for end in text.indices {
            var now = 0
            for cell in Self.cells(String(text[..<end])) {
                for run in cell.runs {
                    if let marker = run[CellMarker.self], !marker.isEmpty { now += 1 }
                    if run.inlinePresentationIntent?.contains(.code) == true { continue }
                    XCTAssertFalse(cell[run.range].characters.contains("<"), "\(text[..<end].suffix(20)) shows \(String(cell[run.range].characters))")
                }
            }
            XCTAssertGreaterThanOrEqual(now, items, String(text[..<end].suffix(20)))
            items = now
        }
        XCTAssertEqual(Self.lines(Self.cells(text)[5]), "a\nb\n2. x\n3. y")
        // A finished row that ends in what looks like a tag keeps it; one still arriving hides it.
        XCTAssertEqual(cell("a <li"), "a <li")
        XCTAssertEqual(Self.lines(Self.cells("| A |\n|---|\n| a <l")[1]), "a")
        XCTAssertEqual(Self.lines(Self.cells("| A |\n|---|\n| a <ol start=\"2")[1]), "a")
        XCTAssertEqual(Self.lines(Self.cells("| A |\n|---|\n| a < b")[1]), "a < b")
    }
}
