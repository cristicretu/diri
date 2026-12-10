@testable import DiriPhone
import XCTest

final class ChatTests: XCTestCase {
    // MARK: - Markdown

    func testReplySplitsIntoBlocks() {
        let blocks = MarkdownBlock.parse("""
        # Title
        First line
        second line

        - one
          wrapped
        2. two
        > quoted
        ```swift
        let a = 1

        let b = 2
        ```
        | A | B |
        |---|---|
        | 1 | 2 |
        ---
        """)
        XCTAssertEqual(blocks.map(kind), ["heading1", "paragraph", "item•", "item2.", "quote", "code", "table", "rule"])
        guard blocks.count == 8 else { return }
        if case let .item(_, _, text) = blocks[2] { XCTAssertEqual(String(text.characters), "one wrapped") }
        if case let .code(language, code) = blocks[5] {
            XCTAssertEqual(language, "swift")
            XCTAssertEqual(code, "let a = 1\n\nlet b = 2")
        }
        if case let .table(header, rows) = blocks[6] {
            XCTAssertEqual(header.count, 2)
            XCTAssertEqual(rows.count, 1)
        }
    }

    /// Replies stream in, so every prefix of one must parse.
    func testEveryPrefixParses() {
        let text = "## A\n- **b** `c\n```\ncode\n```\n| x |\n|--|\n| y |\n[l](u)"
        for end in text.indices { _ = MarkdownBlock.parse(String(text[..<end])) }
        XCTAssertEqual(MarkdownBlock.parse("```\nopen"), [.code(language: nil, "open")])
    }

    func testHashWithoutSpaceIsNotAHeading() {
        XCTAssertEqual(MarkdownBlock.parse("#123 is fixed").map(kind), ["paragraph"])
    }

    private func kind(_ block: MarkdownBlock) -> String {
        switch block {
        case let .heading(level, _): "heading\(level)"
        case .paragraph: "paragraph"
        case let .item(marker, _, _): "item\(marker)"
        case .quote: "quote"
        case .code: "code"
        case .table: "table"
        case .rule: "rule"
        }
    }

    // MARK: - Diff

    func testDiffLinesKeepTheirNumbers() {
        let lines = DiffLine.parse("@@ -10,3 +10,3 @@ func a()\n same\n-old\n+new\n@@ -40 +40 @@\n tail\n")
        XCTAssertEqual(lines.map(\.kind), [.context, .removed, .added, .gap, .context])
        XCTAssertEqual(lines.map(\.number), [10, 11, 11, nil, 40])
    }

    func testOnePatchSplitsIntoFiles() {
        let files = DiffLine.files(in: """
        diff --git a/src/a.ts b/src/a.ts
        --- a/src/a.ts
        +++ b/src/a.ts
        @@ -1 +1,2 @@
        -x
        +y
        +--- not a header
        diff --git a/gone.ts b/gone.ts
        deleted file mode 100644
        --- a/gone.ts
        +++ /dev/null
        @@ -1 +0,0 @@
        -x
        """).map(\.0)
        XCTAssertEqual(files.map(\.path), ["src/a.ts", "gone.ts"])
        XCTAssertEqual(files.map(\.status), ["modified", "deleted"])
        XCTAssertEqual(files.map(\.added), [2, 0])
        XCTAssertEqual(files.map(\.removed), [1, 1])
    }

    // MARK: - Home

    func testHomeSortsByWhatNeedsAPerson() throws {
        let content = HomeSection.build([
            try session("idle", status: "idle", seen: 10),
            try session("done", status: "idle", seen: 1),
            try session("busy", status: "working"),
            try session("asksLater", status: "needsInput", updated: 9),
            try session("asksFirst", status: "needsInput", updated: 4),
            try session("helper", status: "working", parent: "busy"),
            try session("shell", kind: "shell", status: "idle", seen: 1),
        ])
        XCTAssertEqual(content.map(\.section), [.needsYou, .finished, .working, .earlier])
        XCTAssertEqual(content.map { $0.sessions.map(\.id) }, [["asksFirst", "asksLater"], ["done"], ["busy"], ["shell", "idle"]])
    }

    /// A row from today's Mac carries none of the new keys.
    @MainActor
    func testApprovalDecodes() throws {
        let plain = try session("a", status: "needsInput")
        XCTAssertNil(plain.approval)
        XCTAssertFalse(DecisionPanel.applies(to: plain))
        let rich = try session("b", status: "needsInput", extra: #","surface":"chat","approval":{"id":"1","title":"Run a command","detail":"ls"}"#)
        XCTAssertEqual(rich.approval?.detail, "ls")
        XCTAssertTrue(DecisionPanel.applies(to: rich))
    }

    private func session(_ id: String, kind: String = "claudeCode", status: String, updated: Double = 5, seen: Double = 0,
                         parent: String? = nil, extra: String = "") throws -> SessionRecord {
        let status = status == "needsInput" ? #"{"needsInput":{"_0":"permission"}}"# : #"{"\#(status)":{}}"#
        let parent = parent.map { #","parent":"\#($0)""# } ?? ""
        return try JSONDecoder().decode(SessionRecord.self, from: Data(#"""
        {"id":"\#(id)","kind":{"\#(kind)":{}},"cwd":"/p","projectID":"p","title":"\#(id)","status":\#(status),
         "createdAt":1,"updatedAt":\#(updated),"lastSeenAt":\#(seen),"pinned":false\#(parent)\#(extra)}
        """#.utf8))
    }
}
