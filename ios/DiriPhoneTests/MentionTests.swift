import XCTest
@testable import DiriPhone

/// "@" in the message box: files, folders and agents the Mac finds.
final class MentionTests: XCTestCase {
    private func trigger(_ marked: String) -> CompletionTrigger? {
        let at = (marked as NSString).range(of: "|")
        return .at(at.location, in: (marked as NSString).replacingCharacters(in: at, with: ""))
    }

    func testAnAtStartsAMention() {
        XCTAssertEqual(trigger("@|"), .init(kind: .mention, query: "", range: NSRange(location: 0, length: 1)))
        XCTAssertEqual(trigger("see @src/a-b_c.t|s now"), .init(kind: .mention, query: "src/a-b_c.t", range: NSRange(location: 4, length: 13)))
        for text in ["(@a|", "\"@a|", "a, @a|", "x,@a|", "x/@a|", "\n@a|"] { XCTAssertEqual(trigger(text)?.query, "a", text) }
        XCTAssertEqual(trigger("@/re|")?.kind, .mention, "not a command")
    }

    func testAnAddressIsNoMention() {
        for text in ["sam@example|", "a.@b|", "_@x|", "@@x|", "@a |", "@a b|", "|@a"] { XCTAssertNil(trigger(text), text) }
    }

    func testChoosingPutsThePathAndASpace() throws {
        let found = try XCTUnwrap(trigger("see @re|ad please"))
        XCTAssertEqual(found.completing("src/read.ts", in: "see @read please"), .init(range: NSRange(location: 4, length: 5), text: "@src/read.ts", cursor: 17))
        XCTAssertEqual(try XCTUnwrap(trigger("@s|")).completing("src/", in: "@s").text, "@src/ ")
    }

    func testReadsTheMacsList() throws {
        let json = #"{"items":[{"kind":"agent","name":"@Opus","detail":"Claude","provider":"claude"},{"kind":"thread","name":"later"},{"kind":"folder","path":"src/net/"},{"kind":"file","path":"src/net/retry.ts"},{"kind":"file","path":"README.md"},{"kind":"file"}]}"#
        let list = try JSONDecoder().decode(DiriClient.MentionList.self, from: Data(json.utf8))
        XCTAssertFalse(list.indexing)
        let items = list.items.compactMap(CompletionItem.init)
        XCTAssertEqual(items.map(\.title), ["@Opus", "net/", "retry.ts", "README.md"])
        XCTAssertEqual(items.map(\.name), ["Opus", "src/net/", "src/net/retry.ts", "README.md"], "what is typed for it")
        XCTAssertEqual(items.map(\.detail), ["Claude", "src", "src/net", ""])
        XCTAssertEqual(items.map(\.icon), [.agent("claude"), .folder, .file, .file])
    }
}

@MainActor
final class MentionFinderTests: XCTestCase {
    private struct Lost: Error {}

    private var finder: MentionFinder!
    private var asked: [String] = [], found = 0
    private var answers: [String: [DiriClient.MentionList]] = [:]
    private var delay = Duration.zero

    override func setUp() async throws {
        finder = MentionFinder()
        finder.pause = .milliseconds(5)
        finder.onFound = { [unowned self] in found += 1 }
        finder.ask = { [unowned self] query in
            asked.append(query)
            try await Task.sleep(for: delay)
            guard var some = answers[query], !some.isEmpty else { throw Lost() }
            let next = some.removeFirst()
            if !some.isEmpty { answers[query] = some }
            return next
        }
    }

    private func files(_ paths: String..., indexing: Bool = false) -> DiriClient.MentionList {
        .init(items: paths.map { .init(kind: .file, path: $0) }, indexing: indexing)
    }

    private func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0 ..< 200 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done(), what)
    }

    func testFewerLettersFillInUntilTheMacAnswers() async {
        answers = ["s": [files("src/a.ts", "src/send.ts")], "se": [files("src/send.ts", "lib/see.ts")]]
        finder.want("s")
        await until("one answer") { self.found == 1 }
        XCTAssertEqual(finder.items("s").map(\.name), ["src/a.ts", "src/send.ts"])
        delay = .milliseconds(30)
        finder.want("se")
        XCTAssertEqual(finder.items("se").map(\.name), ["src/send.ts"])
        await until("the other") { self.found == 2 }
        XCTAssertEqual(finder.items("se").map(\.name), ["src/send.ts", "lib/see.ts"])
        finder.want("s")
        XCTAssertEqual(asked, ["s", "se"], "known already")
    }

    func testFastTypingAsksOnlyForWhatIsLeft() async {
        delay = .milliseconds(20)
        answers = ["r": [files("r")], "retry": [files("retry.ts")]]
        for query in ["r", "re", "ret", "retr", "retry"] { finder.want(query) }
        await until("both") { self.found == 2 }
        XCTAssertEqual(asked, ["r", "retry"])
    }

    func testAsksAgainWhileTheMacStillReads() async {
        answers = ["a": [files("a.ts", indexing: true), files("a.ts", indexing: true), files("a.ts", "new/a.ts")]]
        finder.want("a")
        await until("all of it") { self.finder.items("a").count == 2 }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(asked.count, 3)
    }

    func testAFailureIsAskedAgainWithTheNextLetter() async {
        finder.want("x")
        await until("asked") { self.asked.count == 1 }
        try? await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(finder.items("x"), [])
        answers = ["x": [files("x.ts")]]
        finder.want("x")
        await until("found") { self.found == 1 }
        finder.forget()
        XCTAssertEqual(finder.items("x"), [], "files change: the next word starts over")
    }

    func testTheListShowsAndTypesThem() async {
        answers = ["": [files("README.md")], "sr": [files("src/a.ts")]]
        let picker = CompletionPicker()
        var text = ""
        picker.onEdit = { text = $0.text }
        picker.source = CompletionSource(key: "k", load: { .init(commands: [.init(name: "review")]) }, expand: { .init(name: $0, body: "") }, mentions: finder.ask)
        picker.sync("@", cursor: 1)
        await until("opens") { picker.isOpen }
        XCTAssertEqual(picker.view.items.map(\.title), ["README.md"])
        picker.sync("@sr", cursor: 3)
        await until("narrows") { picker.view.items.map(\.name) == ["src/a.ts"] }
        picker.press(.choose)
        XCTAssertEqual(text, "@src/a.ts ")
        picker.sync("/", cursor: 1)
        await until("commands") { picker.view.items.map(\.title) == ["/review"] }
        picker.source = CompletionSource(key: "old", load: { .init() }, expand: { .init(name: $0, body: "") })
        picker.sync("@", cursor: 1)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(picker.isOpen, "an older Mac can't look")
    }
}
