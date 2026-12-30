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
        // Read as it arrives, a letter or a few at a time, it comes out the same.
        let hard = text + "\n\n- a\n\n  more of a\n\n  - b\n\n---x\n\n> q\n> r\n\n![a](b.png) ![c](d.png)\n\n```\n\nx\n\n```\n\nLast\r\n \t\n1. one\n---\ntwo"
        for step in [1, 3, 7] {
            var arriving = MarkdownBlock.Arriving()
            for count in stride(from: 0, through: hard.count, by: step) {
                let part = String(hard.prefix(count))
                XCTAssertEqual(arriving.read(part), MarkdownBlock.parse(part), part)
            }
            XCTAssertEqual(arriving.read("Another\n\nreply"), MarkdownBlock.parse("Another\n\nreply"), "written over")
        }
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
        case let .media(_, _, isVideo): isVideo ? "video" : "image"
        case .rule: "rule"
        }
    }

    // MARK: - Pictures

    private func message(_ text: String, _ urls: [String?]) -> ChatMessage {
        ChatMessage(id: "m", role: "user", text: text, attachments: urls.map { .init(name: "a", url: $0) })
    }

    func testTextThatOnlyPointsAtPicturesIsNotShown() {
        for (text, urls) in [("[Image 1]", ["/1"]), (" [Image 1]\n\n[Image 2] ", ["/1", "/2"]), ("[Image 1][Image 1]", ["/1"]),
                             ("[Image 1]", ["/1", "/2"]), ("[Image 1]", ["/1", nil]), ("", ["/1"]), (" \n", ["/1"])] as [(String, [String?])] {
            XCTAssertEqual(message(text, urls).shownText, "", "\(text) \(urls)")
        }
    }

    func testAnyOtherTextIsShownAsWritten() {
        for (text, urls) in [("Fix [Image 1]", ["/1"]), ("[Image 1].", ["/1"]), ("> quoted\n\n[Image 1]", ["/1"]),
                             ("[Image 2]", ["/1"]), ("[Image 1] [Image 2]", ["/1", nil]), ("[Image 0]", ["/1"]), ("[Image 01]", ["/1"]),
                             ("[image 1]", ["/1"]), ("[Image 99999999999999999999]", ["/1"]),
                             // A queued message's pictures have no address: without its text nothing would show.
                             ("[Image 1]", [nil]), ("[Image 1]", [])] as [(String, [String?])] {
            XCTAssertEqual(message(text, urls).shownText, text, "\(text) \(urls)")
        }
        XCTAssertEqual(ChatMessage(id: "m", role: "user", text: "[Image 1]").shownText, "[Image 1]")
    }

    @MainActor
    func testPicturesStandAlone() throws {
        func turn(_ content: UserTurn.Content) -> UserTurn {
            let turn = UserTurn(frame: CGRect(x: 0, y: 0, width: 360, height: UserTurn.height(content, 360)))
            turn.set(content)
            turn.layoutIfNeeded()
            return turn
        }
        func strip(_ turn: UserTurn) throws -> UIView {
            try XCTUnwrap(turn.subviews.first { $0.accessibilityIdentifier == "message-pictures" })
        }
        let one = turn(.init(text: "", pictures: ["/1"])), two = turn(.init(text: "", pictures: ["/1", "/2"]))
        let words = turn(.init(text: "Fix this", pictures: ["/1"]))
        XCTAssertEqual(one.bounds.height, Odin.pt(64), "the picture and nothing under it")
        XCTAssertEqual(two.bounds.height, Odin.pt(64))
        XCTAssertGreaterThan(words.bounds.height, Odin.pt(64 + 8))
        XCTAssertTrue(one.subviews.contains { $0 is BorderedView && $0.isHidden })
        XCTAssertTrue(words.subviews.contains { $0 is BorderedView && !$0.isHidden })
        XCTAssertEqual(try strip(one).frame, CGRect(x: 360 - Odin.pt(64), y: 0, width: Odin.pt(64), height: Odin.pt(64)))
        XCTAssertEqual(try strip(two).subviews.map(\.frame.minX), [0, Odin.pt(64) + Odin.pt(8)], "first on the left")
        XCTAssertEqual(try strip(one).accessibilityLabel, "Picture")
        XCTAssertEqual(try strip(two).accessibilityLabel, "2 pictures")
        XCTAssertTrue(try strip(one).isAccessibilityElement)
        XCTAssertFalse(try strip(words).isAccessibilityElement, "the words speak for themselves")
        // The same view, used again for another message.
        two.set(.init(text: "Only words"))
        XCTAssertFalse(try strip(two).isAccessibilityElement)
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

    // MARK: - Sidebar

    @MainActor
    private func outline(_ sessions: [SessionRecord], _ change: (inout SidebarOutline.State) -> Void = { _ in }) -> [SidebarOutline.Item] {
        var state = SidebarOutline.State()
        change(&state)
        return SidebarOutline.build(sessions, projects: [:], state: state, now: Date(timeIntervalSince1970: 100))
    }

    @MainActor
    func testSidebarListsNewestFirstUnderTheirProject() throws {
        let items = outline([
            try session("old", status: "idle", updated: 1, seen: 10),
            try session("busy", status: "working", updated: 3),
            try session("asks", status: "needsInput", updated: 2),
            try session("gone", status: "idle", extra: #","settled":true"#),
        ])
        XCTAssertEqual(items.map(\.key), ["search", "new", "folder:p", "session:busy", "session:asks", "session:old", "gap", "settled"])
        guard case let .session(asks) = items[4], case let .session(busy) = items[3] else { return XCTFail("not rows") }
        XCTAssertEqual(asks.trailing, .needsYou)
        XCTAssertTrue(asks.news)
        XCTAssertEqual(busy.trailing, .working)
        XCTAssertFalse(busy.news)
    }

    @MainActor
    func testLongProjectsFoldButKeepTheOpenChat() throws {
        let sessions = try (0 ..< 9).map { try session("s\($0)", status: "idle", updated: Double(50 - $0), seen: 99) }
        let items = outline(sessions) { $0.selected = "s8" }
        XCTAssertEqual(items.compactMap { if case let .session(row) = $0 { row.id } else { nil } }, ["s0", "s1", "s2", "s3", "s4", "s5", "s8"])
        XCTAssertEqual(items.last, .more(project: "p", hidden: 2))
        XCTAssertEqual(outline(sessions) { $0.expanded = ["p"] }.last, .more(project: "p", hidden: 0))
    }

    @MainActor
    func testAClosedProjectShowsItsLoudestState() throws {
        let items = outline([
            try session("busy", status: "working"), try session("asks", status: "needsInput"), try session("idle", status: "idle", seen: 99),
        ]) { $0.closed = ["p"] }
        XCTAssertEqual(items.last, .folder(.init(id: "p", name: "p", open: false, count: 3, signal: .attention)))
    }

    @MainActor
    func testStartedSessionsSitUnderTheirParent() throws {
        let items = outline([
            try session("top", status: "idle", updated: 1, seen: 99),
            try session("other", status: "idle", updated: 2, seen: 99),
            try session("child", status: "idle", updated: 9, seen: 99, parent: "top"),
            // Two that name each other must still be listed.
            try session("loopA", status: "idle", updated: 0, seen: 99, parent: "loopB"),
            try session("loopB", status: "idle", updated: 0, seen: 99, parent: "loopA"),
        ])
        let rows = items.compactMap { if case let .session(row) = $0 { row } else { nil } }
        XCTAssertEqual(rows.prefix(3).map(\.id), ["other", "top", "child"])
        XCTAssertEqual(rows.prefix(3).map(\.depth), [0, 0, 1])
        XCTAssertEqual(Set(rows.map(\.id)).count, 5)
    }

    func testAgesAndDurations() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual([30, 300, 7200, 200_000, 700_000].map { SidebarOutline.age((1_000_000 - $0) * 1000, now: now) }, ["now", "5m", "2h", "2d", "1w"])
        XCTAssertEqual([48, 720, 754, 4330].map(SidebarOutline.worked), ["48s", "12m", "12m 34s", "1h 12m"])
    }

    // MARK: - Reply layout

    func testProseSharesOneViewAroundCode() {
        let parts = ProsePart.split(MarkdownBlock.parse("# A\ntext\n- one\n```\ncode\n```\nafter"))
        XCTAssertEqual(parts.map(\.kind), [0, 2, 0])
    }

    /// A row from today's Mac carries none of the new keys.
    @MainActor
    func testApprovalDecodes() throws {
        let plain = try session("a", status: "needsInput")
        XCTAssertNil(plain.approval)
        let rich = try session("b", status: "needsInput", extra: #","surface":"chat","approval":{"id":"1","title":"Run a command","detail":"ls"}"#)
        XCTAssertEqual(rich.approval?.detail, "ls")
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
