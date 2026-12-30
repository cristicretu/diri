import XCTest
@testable import DiriPhone

final class SignInTests: XCTestCase {
    /// Rows as the Mac sends them; one that ends in \ carries on in the next.
    private func rows(_ lines: [String]) -> [TermLine] {
        lines.map { line in
            let wrapped = line.hasSuffix("\\")
            return TermLine(runs: [TermRun(wrapped ? String(line.dropLast()) : line)], wrapped: wrapped)
        }
    }

    private func find(_ lines: [String], cols: Int) -> [String] {
        let lines = rows(lines)
        return TerminalLinks.find(in: 0 ..< lines.count, cols: cols) { lines[$0] }.map(\.url.absoluteString)
    }

    func testLinksInALine() {
        XCTAssertEqual(find(["see https://a.dev/x, (https://b.dev/y_(z)) and http://c.dev."], cols: 80),
                       ["https://a.dev/x", "https://b.dev/y_(z)", "http://c.dev"])
        XCTAssertEqual(find(["https:// nothing", "ahttp", ""], cols: 80), [])
    }

    func testLinkBrokenByTheTerminal() {
        let url = "https://auth.example/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A8976%2Fcb&state=abc"
        for cols in 20 ... 90 { // 22, 44 and 88 end it at the edge
            var lines = stride(from: 0, to: url.count, by: cols).map { at in String(url.dropFirst(at).prefix(cols)) + "\\" }
            lines[lines.count - 1].removeLast()
            XCTAssertEqual(find(["Visit:"] + lines + ["Paste code here"], cols: cols), [url], "\(cols)")
        }
        // An older Mac app does not say which rows carry on.
        XCTAssertEqual(find(["https://a.dev/aaaaaa", "bbb", "Paste code here"], cols: 20), ["https://a.dev/aaaaaabbb"])
        // The last row nearly reaches the edge: a word under it is not part of it.
        XCTAssertEqual(find(["https://a.dev/aaaaaa\\", "bbbbbbbbbbbbbbbbb", "waiting"], cols: 20), ["https://a.dev/aaaaaabbbbbbbbbbbbbbbbb"])
        // A space at the edge ends it.
        XCTAssertEqual(find(["https://a.dev/aaaaa \\", "bbb"], cols: 20), ["https://a.dev/aaaaa"])
    }

    func testLinkBrokenByTheProgram() {
        XCTAssertEqual(find(["  https://a.dev/aaaaaaaaaaaaaaaaaa", "  bbbb", "  Paste code"], cols: 38), ["https://a.dev/aaaaaaaaaaaaaaaaaabbbb"])
        XCTAssertEqual(find(["open https://a.dev/x", "Done"], cols: 80), ["https://a.dev/x"])
        XCTAssertEqual(find(["https://a.dev/aaaaaa", "https://b.dev/"], cols: 20), ["https://a.dev/aaaaaa", "https://b.dev/"])
    }

    func testTapFindsTheWholeLink() {
        let lines = rows(["日本 https://a.dev/aaa\\", "bbb rest"])
        let at = { (line: Int, column: Int) in
            TerminalLinks.link(line: line, column: column, total: 2, cols: 22) { lines[$0] }?.absoluteString
        }
        XCTAssertNil(at(0, 4))
        XCTAssertEqual(at(0, 5), "https://a.dev/aaabbb")
        XCTAssertEqual(at(1, 2), "https://a.dev/aaabbb")
        XCTAssertNil(at(1, 4))
    }

    func testSelectableTextJoinsBrokenLines() {
        let lines = rows(["12345\\", "67", "", "word \\", "next", "abcd \\", "日本", "12345", "ab", ""])
        XCTAssertEqual(TerminalLinks.text(of: 0 ..< lines.count) { lines[$0] }, "1234567\n\nword next\nabcd日本\n12345\nab")
    }

    /// The links these tools print or open (December 2026).
    func testKnownTools() throws {
        let page = { (text: String) in SignInPage(URL(string: text)!) }
        XCTAssertEqual(page("https://claude.com/cai/oauth/authorize?code=true&redirect_uri=http%3A%2F%2Flocalhost%3A55606%2Fcallback&state=s1")?.comesBack,
                       .init(port: 55606, path: "/callback", state: "s1"))
        XCTAssertEqual(page("https://dash.cloudflare.com/oauth2/auth?redirect_uri=http%3A%2F%2Flocalhost%3A8976%2Foauth%2Fcallback&state=x")?.comesBack?.port, 8976)
        let npm = try XCTUnwrap(page("https://www.npmjs.com/login?next=/login/cli/0a1b"))
        XCTAssertNil(npm.comesBack)
        XCTAssertEqual(npm.site, "npmjs.com")
        XCTAssertNotNil(page("https://github.com/login/device"))
        XCTAssertNil(page("https://github.com/cristicretu/diri/pull/12"))
        XCTAssertNil(page("http://localhost:5173/login"))
        XCTAssertNil(page("https://evil.example/?next=https%3A%2F%2Fa.dev"))
    }

    func testARedirectOnTheMacIsNotTheLastAnswer() {
        let stays = { (head: String) in PreviewRelay.redirectsHere(Data("\(head)\r\n\r\n".utf8)) }
        XCTAssertTrue(stays("HTTP/1.1 302 Found\r\nLocation: http://localhost:1455/success"))
        XCTAssertTrue(stays("HTTP/1.1 301 Moved\r\nlocation: /done"))
        XCTAssertFalse(stays("HTTP/1.1 302 Found\r\nLocation: https://claude.com/done?from=localhost"))
        XCTAssertFalse(stays("HTTP/1.1 302 Found\r\nLocation: //example.com/"))
        XCTAssertFalse(stays("HTTP/1.1 200 OK\r\nLocation: /done"))
    }

    func testOnlyTheAwaitedRequestComesBack() {
        let back = SignInPage.Return(port: 8976, path: "/oauth/callback", state: "s1")
        let head = { (line: String) in Data("\(line) HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8) }
        XCTAssertTrue(back.matches(head("GET /oauth/callback?code=a&state=s1")))
        XCTAssertTrue(back.matches(head("GET /oauth/callback?error=access_denied")))
        XCTAssertFalse(back.matches(head("GET /oauth/callback?code=a&state=other")))
        XCTAssertFalse(back.matches(head("GET /?code=a&state=s1")))
        XCTAssertFalse(back.matches(head("DELETE /oauth/callback?state=s1")))
        XCTAssertFalse(back.matches(Data("nonsense".utf8)))
    }
}
