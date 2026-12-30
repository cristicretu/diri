import XCTest
@testable import DiriPhone

/// Comments on lines of a diff: what the agent reads, and where they are after
/// the file changed.
final class DiffCommentTests: XCTestCase {
    private let patch = "@@ -10,4 +10,5 @@ func a()\n same\n-old one\n-old two\n+new one\n+new two\n+new three\n tail\n@@ -40 +41 @@\n end\n"
    private var lines: [DiffLine] { DiffLine.parse(patch) }

    private func comment(_ rows: ClosedRange<Int>, _ text: String = "Why?", in lines: [DiffLine]? = nil, path: String = "src/a.ts") throws -> DiffComment {
        var made = try XCTUnwrap(DiffComments.make(on: rows, of: lines ?? self.lines, in: path))
        made.text = text
        return made
    }

    func testLinesKnowBothTheirNumbers() {
        XCTAssertEqual(lines.map(\.old), [10, 11, 12, nil, nil, nil, 13, nil, 40])
        XCTAssertEqual(lines.map(\.new), [10, nil, nil, 11, 12, 13, 14, nil, 41])
        XCTAssertEqual(DiffLine.parse("@@ -1 +1 @@\r\n-a\r\n+b\r\n").map(\.text), ["a", "b"], "Windows line ends")
        XCTAssertEqual(DiffLine.parse("@@ -1 +1 @@\n+\u{301}x\n").map(\.kind), [.added], "an accent joins the mark before it")
    }

    func testTheLastLineDecidesTheSide() throws {
        XCTAssertEqual(try comment(3 ... 4).span, "lines 11–12")
        XCTAssertEqual(try comment(1 ... 1).span, "removed line 11")
        XCTAssertEqual(try comment(0 ... 2).span, "removed lines 10–12", "the old file's numbers")
        XCTAssertEqual(try comment(1 ... 3).span, "line 11", "removed lines and the one that replaced them")
        XCTAssertEqual(try comment(1 ... 3).lines, ["-old one", "-old two", "+new one"])
        XCTAssertEqual(try comment(0 ... 0).place, "a.ts, line 10")
        XCTAssertNil(DiffComments.make(on: 7 ... 7, of: lines, in: "a"), "nothing between two parts")
        XCTAssertNil(DiffComments.make(on: 8 ... 9, of: lines, in: "a"))
    }

    /// `diff_comments_prompt` in `diff_comments.odin`.
    func testTheAgentReadsWhatTheMacSends() throws {
        let long = DiffLine.parse("@@ -0,0 +1,8 @@\n" + (1 ... 8).map { "+l\($0)" }.joined(separator: "\n"))
        let all = [try comment(3 ... 4, " Two at once? \n"), try comment(1 ... 1, "Keep this"), try comment(0 ... 7, "Split it", in: long, path: "b c.ts"),
                   try comment(0 ... 0, "  ")]
        XCTAssertEqual(DiffComments.compose("Look.", all), """
        Look.

        Review comments on the diff (Uncommitted, vs HEAD):

        src/a.ts:11-12
        > +new one
        > +new two
        Two at once?

        src/a.ts:11 (old)
        > -old one
        Keep this

        b c.ts:1-8
        > +l1
        > +l2
        > +l3
        > +l4
        > +l5
        > +l6
        > …
        Split it
        """)
        XCTAssertEqual(DiffComments.compose("Only words", []), "Only words")
        XCTAssertEqual(DiffComments.compose("", [all[3]]), "", "no words, no comment")
    }

    func testCommentsComeOffAMessageAgain() throws {
        let block = DiffComments.compose([try comment(3 ... 3, "One\n\ntwo")])
        XCTAssertEqual(DiffComments.split("Look.\n\nTwice.\n\n" + block).words, "Look.\n\nTwice.")
        XCTAssertEqual(DiffComments.split("Look.\n\n" + block).block, block)
        XCTAssertEqual(DiffComments.split(block).words, "")
        for plain in ["", "Review comments on the diff, please", "I saw Review comments on the diff (Uncommitted, vs HEAD):\n\nthere"] {
            XCTAssertEqual(DiffComments.split(plain).words, plain)
            XCTAssertEqual(DiffComments.split(plain).block, "")
        }
    }

    func testALongLineIsClipped() throws {
        let long = DiffLine.parse("@@ -0,0 +1 @@\n+" + String(repeating: "ș", count: 5000))
        let made = try comment(0 ... 0, in: long)
        XCTAssertLessThan(made.lines[0].utf8.count, 410)
        XCTAssertTrue(made.lines[0].hasPrefix("+ș") && made.lines[0].hasSuffix("ș…"), "no half letter")
        XCTAssertEqual(DiffComments.find(made, in: long)?.row, 0, "and is still found")
    }

    func testOnlyWhatFitsGoesWithANote() throws {
        let some = [try comment(3 ... 3, String(repeating: "a", count: 100)), try comment(4 ... 4, String(repeating: "b", count: 100))]
        XCTAssertEqual(DiffComments.fitting(some, beside: "No.", in: 8000), some)
        XCTAssertEqual(DiffComments.fitting(some, beside: "No.", in: 250), [some[0]])
        XCTAssertEqual(DiffComments.fitting(some, beside: "No.", in: 20), [])
    }

    // MARK: - After the file changed

    private func find(_ comment: DiffComment, _ patch: String) -> String? {
        DiffComments.find(comment, in: DiffLine.parse(patch)).map { "\($0.comment.first)-\($0.comment.last) under \($0.row)" }
    }

    func testACommentGoesWithItsLines() throws {
        let made = try comment(3 ... 4)
        XCTAssertEqual(find(made, patch), "11-12 under 4", "where it was")
        XCTAssertEqual(find(made, "@@ -1,2 +1,5 @@\n+top\n same\n+new one\n+new two\n+new three\n"), "3-4 under 3", "moved")
        XCTAssertEqual(find(made, "@@ -1,2 +1,3 @@\n same\n new one\n-gone\n new two\n"), "2-3 under 3", "committed lines are context now")
        XCTAssertNil(find(made, "@@ -1 +1,2 @@\n+new one\n+new 2\n"), "one of them changed")
        XCTAssertNil(find(made, "@@ -1 +1 @@\n+new one\n@@ -9 +9 @@\n+new two\n"), "no longer together")
        XCTAssertNil(find(made, ""))
        let old = try comment(1 ... 2)
        XCTAssertEqual(find(old, "@@ -30,2 +10 @@\n-old one\n-old two\n+other\n"), "30-31 under 1")
        XCTAssertNil(find(old, "@@ -1 +1,2 @@\n+old one\n+old two\n"), "the same words, added: another side")
    }

    func testTheLinesAroundDecideBetweenTwins() throws {
        let twins = "@@ -1 +1,7 @@\n+a\n+}\n+b\n+}\n+c\n+}\n+d\n", lines = DiffLine.parse(twins)
        let second = try comment(3 ... 3, in: lines)
        XCTAssertEqual(find(second, twins), "4-4 under 3")
        XCTAssertEqual(find(second, "@@ -1 +1,8 @@\n+new\n+a\n+}\n+b\n+}\n+c\n+}\n+d\n"), "5-5 under 4")
        XCTAssertNil(find(second, "@@ -20 +20,4 @@\n+x\n+}\n+y\n+}\n"), "either could be it")
    }
}

/// Picking lines and writing, as taps do it.
@MainActor
final class DiffReviewTests: XCTestCase {
    private var saved: UserDefaults!
    private var store: ChatStore!
    private var review: DiffReview!
    private let model = AppModel(), id = "s_review-\(UUID().uuidString)"
    private let lines = DiffLine.parse("@@ -1,5 +1,6 @@\n one\n two\n-three\n+3\n+3.5\n four\n five\n@@ -50 +51 @@\n fifty\n")

    override func setUp() async throws {
        saved = try XCTUnwrap(UserDefaults(suiteName: id))
        store = ChatStore(sessionID: id, model: model, saved: saved)
        open()
    }

    override func tearDown() async throws { saved.removePersistentDomain(forName: id) }

    private func open(_ files: [String] = ["a", "b"]) {
        review = DiffReview(store)
        _ = review.listed(files.map { FileChange(path: $0, status: "modified", added: 1, removed: 1) })
        for file in files { review.show(lines, of: file) }
    }

    func testTapsPickALineOrARange() {
        review.tap(1, of: "a")
        XCTAssertEqual(review.rows, 1 ... 1)
        review.tap(4, of: "a")
        XCTAssertEqual(review.rows, 1 ... 4)
        review.tap(0, of: "a")
        XCTAssertEqual(review.rows, 0 ... 4)
        review.tap(3, of: "a")
        XCTAssertEqual(review.rows, 0 ... 3, "the nearer end moves in")
        review.tap(3, of: "a")
        XCTAssertEqual(review.rows, 3 ... 3, "an end stays alone")
        review.tap(3, of: "a")
        XCTAssertNil(review.current, "and lets go")
        review.tap(7, of: "a")
        XCTAssertNil(review.current, "the gap is no line")
    }

    func testAChoiceStaysInOnePartOfOneFile() {
        review.tap(1, of: "a")
        review.tap(8, of: "a")
        XCTAssertEqual(review.rows, 8 ... 8)
        review.tap(1, of: "b")
        XCTAssertEqual(review.rows, 1 ... 1)
        XCTAssertFalse(review.isPicked(1, of: "a"))
        XCTAssertTrue(review.isPicked(1, of: "b"))
        XCTAssertEqual(store.comments, [], "lines alone are no comment")
    }

    func testNudgingMovesTheLastTouchedEnd() {
        review.tap(1, of: "a")
        review.nudge(1)
        XCTAssertEqual(review.rows, 2 ... 2)
        review.tap(5, of: "a")
        review.nudge(1)
        XCTAssertEqual(review.rows, 2 ... 6)
        XCTAssertFalse(review.canNudge(1), "the part ends")
        review.tap(1, of: "a")
        review.nudge(-1)
        XCTAssertEqual(review.rows, 0 ... 6)
        XCTAssertFalse(review.canNudge(-1))
        XCTAssertEqual(review.anchor, DiffRowID(path: "a", row: 0))
    }

    func testAWordIsKeptAtOnce() throws {
        review.tap(2, of: "a")
        review.text = "W"
        XCTAssertEqual(store.comments.map(\.span), ["removed line 3"])
        // iOS ends the app here.
        XCTAssertEqual(ChatStore(sessionID: id, model: model, saved: saved).comments, store.comments)
        review.text = "Why?"
        review.tap(4, of: "a")
        XCTAssertEqual(store.comments.map(\.text), ["Why?"], "still the same comment")
        XCTAssertEqual(store.comments.map(\.span), ["lines 3–4"])
        XCTAssertEqual(review.comments(under: 4, of: "a"), [], "it is in the field")
        review.finish()
        XCTAssertEqual(review.comments(under: 4, of: "a").map(\.text), ["Why?"])
        review.tap(0, of: "b")
        review.text = "Here too"
        XCTAssertEqual(store.comments.map(\.path), ["a", "b"])
        review.text = " "
        XCTAssertEqual(store.comments.map(\.path), ["a"])
    }

    func testCancelPutsItBackAsItWas() throws {
        review.tap(0, of: "a")
        review.text = "First"
        review.finish()
        review.edit(try XCTUnwrap(store.comments.first).id)
        XCTAssertEqual(review.rows, 0 ... 0)
        XCTAssertFalse(review.isNew)
        review.tap(5, of: "a")
        review.text = "Changed"
        review.cancel()
        XCTAssertEqual(store.comments.map(\.text), ["First"])
        XCTAssertEqual(review.comments(under: 0, of: "a").count, 1)
        review.tap(1, of: "a")
        review.text = "Never mind"
        review.cancel()
        XCTAssertEqual(store.comments.map(\.text), ["First"])
        review.remove(store.comments[0])
        XCTAssertEqual(store.comments, [])
    }

    func testAChangedFileMovesOrLosesAComment() throws {
        review.tap(3, of: "a")
        review.text = "On 3"
        review.finish()
        review.tap(4, of: "b")
        review.text = "On 3.5"
        review.finish()

        review = DiffReview(store)
        XCTAssertEqual(review.listed([FileChange(path: "a", status: "modified", added: 1, removed: 1)]), ["a"], "opened for its comment")
        XCTAssertEqual(review.unlisted.map(\.text), ["On 3.5"])
        XCTAssertEqual(review.lost(in: "a"), [], "not known before its lines are here")
        review.show(DiffLine.parse("@@ -1 +1,2 @@\n+zero\n+3\n"), of: "a")
        XCTAssertEqual(review.comments(under: 1, of: "a").map(\.span), ["line 2"])
        XCTAssertEqual(store.comments[0].first, 2, "sent with its new number")
        review.show(DiffLine.parse("@@ -1 +1 @@\n+zero\n"), of: "a")
        XCTAssertEqual(review.lost(in: "a").map(\.text), ["On 3"])
        XCTAssertEqual(store.comments.count, 2, "both still go to the agent")

        // Opened again, it takes the line that is tapped.
        review.edit(store.comments[0].id)
        XCTAssertNil(review.rows)
        review.tap(0, of: "a")
        XCTAssertEqual(store.comments[0].lines, ["+zero"])
        XCTAssertEqual(store.comments.count, 2)
    }

    // MARK: - With the message

    private func comment(_ text: String, row: Int = 0) throws -> DiffComment {
        var made = try XCTUnwrap(DiffComments.make(on: row ... row, of: lines, in: "a"))
        made.text = text
        return made
    }

    func testCommentsGoWithTheMessageAndComeBack() throws {
        let one = try comment("One")
        store.comments = [one]
        store.quotes = [ChatQuote(text: "said")]
        store.draft = "typed"
        store.send()
        XCTAssertEqual(store.comments, [])
        let item = try XCTUnwrap(store.outbox.first)
        XCTAssertEqual(item.text, "> said\n\ntyped\n\nReview comments on the diff (Uncommitted, vs HEAD):\n\na:1\n>  one\nOne")
        XCTAssertNil(item.typed)
        // Taken back after more was written: the draft stays, the comments all wait.
        store.comments = [try comment("Two", row: 1)]
        store.draft = "new"
        store.discard(item.id)
        XCTAssertEqual(store.draft, "new")
        XCTAssertEqual(store.comments.map(\.text), ["One", "Two"])

        store.draft = ""
        store.send()
        let both = try XCTUnwrap(store.outbox.first)
        XCTAssertTrue(both.text.hasPrefix("Review comments"), "comments alone are a message")
        store.discard(both.id)
        XCTAssertEqual(store.draft, "")
        XCTAssertEqual(store.comments.map(\.text), ["One", "Two"])
    }

    func testANoteThatDidNotArriveGivesItsCommentsBack() throws {
        store.comments = [try comment("One"), try comment("Two", row: 1)]
        store.draft = "No."
        let some = [store.comments[0]]
        let held = store.hold(DiffComments.compose(store.draft, some), comments: some)
        XCTAssertEqual(store.comments.map(\.text), ["Two"], "the ones that did not fit wait")
        // The app is closed before the Mac answers.
        let again = ChatStore(sessionID: id, model: model, saved: saved)
        XCTAssertEqual(again.draft, "No.")
        XCTAssertEqual(again.comments.map(\.text), ["One", "Two"])
        store.release(held, arrived: false)
        XCTAssertEqual(store.draft, "No.")
        XCTAssertEqual(store.comments.map(\.text), ["One", "Two"])
    }

    func testAShellTakesNoComments() throws {
        for (kind, takes) in [("shell", false), ("claudeCode", true)] {
            let session = try JSONDecoder().decode(SessionRecord.self, from: Data(#"""
            {"id":"s","kind":{"\#(kind)":{}},"cwd":"/p","projectID":"p","title":"s","status":{"idle":{}},
             "createdAt":1,"updatedAt":1,"lastSeenAt":1,"pinned":false}
            """#.utf8))
            XCTAssertEqual(DiffReview.isFor(session), takes, kind)
        }
    }
}
