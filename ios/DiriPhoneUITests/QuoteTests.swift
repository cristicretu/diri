import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: quoting from a chat. Uses the
/// same variables as `ScreenshotTests`.
@MainActor
final class QuoteTests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(_ session: String = "s_search") throws {
        continueAfterFailure = false
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        let at = try XCTUnwrap(URLComponents(string: link))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(at.host ?? ""):\(at.port ?? 80)/fixture/reset")))
        request.httpMethod = "POST"
        let done = expectation(description: "reset")
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 40)
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-session", session, "-chat.unsent", "0"]
        app.launch()
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        sleep(2)
    }

    private var field: XCUIElement { app.textViews["composer-field"].firstMatch }
    private var removes: XCUIElementQuery { app.buttons.matching(identifier: "quote-remove") }

    private func words(_ start: String) -> XCUIElement {
        app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@ AND identifier != 'composer-field'", start)).firstMatch
    }

    private func item(_ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND elementType != 1", title)).firstMatch
    }

    private func save(_ name: String) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    /// What the Mac was sent last.
    private func sent(_ session: String) throws -> String {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:)))
        let url = try XCTUnwrap(URL(string: "http://\(link.host ?? ""):\(link.port ?? 80)/api/session/\(session)/messages?limit=40&token=fixture"))
        var request = URLRequest(url: url)
        nonisolated(unsafe) var text = ""
        request.setValue("fixture", forHTTPHeaderField: "X-Diri-Token")
        let done = expectation(description: "messages")
        URLSession.shared.dataTask(with: request) { data, _, _ in
            let page = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let users = (page?["messages"] as? [[String: Any]])?.filter { $0["role"] as? String == "user" }
            text = users?.last?["text"] as? String ?? ""
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return text
    }

    /// Holds a point until `title` is offered. The simulator loses the first hold after a launch.
    private func hold(_ point: XCUICoordinate, for title: String) {
        for _ in 0 ..< 3 {
            point.press(forDuration: 1.5)
            // Long enough for a busy Mac: another press would land on the menu.
            if item(title).waitForExistence(timeout: 8) { return }
        }
        XCTFail("holding never offered \(title)")
    }

    private func quote() {
        let quote = item("Quote")
        XCTAssertTrue(quote.waitForExistence(timeout: 4))
        quote.tap()
        sleep(1)
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); sleep(1) }
    }

    func testQuotingAParagraphAndASelection() throws {
        try launch("s_search")
        let part = app.textViews.matching(NSPredicate(format: "label BEGINSWITH 'One gap'")).firstMatch
        hold(part.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)), for: "Quote reply")
        quote()
        XCTAssertEqual(removes.count, 1)
        // A double tap on the reply's words selects one.
        words("I'm writing").coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 60, dy: 12)).doubleTap()
        XCTAssertTrue(item("Quote").waitForExistence(timeout: 8))
        XCTAssertFalse(item("Quote reply").exists, "the words' own menu")
        save("1-select")
        quote()
        XCTAssertEqual(removes.count, 2)
        field.typeText("Is this still true?")
        save("3-composer")
        app.buttons["composer-queue"].firstMatch.tap()
        sleep(2)
        XCTAssertEqual(removes.count, 0, "sent: the quotes leave the composer")
        XCTAssertEqual(try sent("s_search"), "> [1]\n> One gap: edits made offline are searchable only after the next launch.\n\n> [2]\n> writing\n\nIs this still true?")
        save("4-sent")
    }

    func testAQueuedMessageKeepsItsMenu() throws {
        try launch("s_search")
        hold(words("Also benchmark").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), for: "Edit")
        save("9-queued-menu")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Steer'")).firstMatch.exists)
        XCTAssertTrue(item("Remove").exists)
        for title in ["Quote", "Quote reply", "Copy"] { XCTAssertFalse(item(title).exists, title) }
    }

    func testQuotingAWholeReplyAndTakingItOut() throws {
        try launch("s_receipts")
        app.swipeDown(velocity: .fast)
        app.swipeDown(velocity: .fast)
        sleep(1)
        app.buttons["turn-steps"].firstMatch.press(forDuration: 1)
        sleep(1)
        save("5-hold-reply")
        quote()
        XCTAssertEqual(removes.count, 1)
        save("6-reply-quoted")
        removes.firstMatch.tap()
        XCTAssertTrue(removes.firstMatch.waitForNonExistence(timeout: 3))
        app.buttons["turn-steps"].firstMatch.press(forDuration: 1)
        quote()
        app.buttons["composer-send"].firstMatch.tap()
        sleep(3)
        save("7-only-a-quote")
        XCTAssertTrue(try sent("s_receipts").hasPrefix("> "))
        XCTAssertFalse(try sent("s_receipts").hasPrefix("> [1]"), "one quote has no number")
        // A long quote opens with a tap, and closes with another.
        let quoted = app.staticTexts["quote"].firstMatch, closed = quoted.frame.height
        quoted.tap()
        sleep(1)
        save("7-quote-open")
        XCTAssertGreaterThan(quoted.frame.height, closed + 20)
        quoted.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 40, dy: 20)).tap()
        sleep(1)
        XCTAssertEqual(quoted.frame.height, closed, accuracy: 1)
    }

    func testHoldingAParagraphOfAReply() throws {
        try launch("s_receipts")
        let part = words("What I left alone").coordinate(withNormalizedOffset: .zero)
        // Its second paragraph, under the heading.
        hold(part.withOffset(CGVector(dx: 80, dy: 60)), for: "Quote reply")
        for title in ["Quote", "Copy"] { XCTAssertTrue(item(title).exists, title) }
        save("10-hold-paragraph")
        quote()
        XCTAssertEqual(removes.count, 1)
        save("11-paragraph-quoted")
        app.buttons["composer-send"].firstMatch.tap()
        sleep(3)
        XCTAssertEqual(try sent("s_receipts"), "> The 212 customers who already got two copies. Their orders are fine, and a correction email would be a third message. If you want one anyway, `scripts/receipts.ts --list-duplicates` prints the addresses.")
    }

    func testHoldingCodeQuotesItWithItsFence() throws {
        try launch("s_receipts")
        let code = words("await mail.send").coordinate(withNormalizedOffset: .zero)
        hold(code.withOffset(CGVector(dx: 60, dy: 30)), for: "Quote reply")
        save("12-hold-code")
        quote()
        XCTAssertEqual(removes.count, 1)
        app.buttons["composer-send"].firstMatch.tap()
        sleep(3)
        XCTAssertEqual(try sent("s_receipts"), "> ```ts\n> await mail.send(receipt, {\n>   idempotencyKey: `receipt-${order.id}`,\n>   timeout: 10_000,\n> })\n> ```")
    }

    func testYourOwnMessageIsNotQuoted() throws {
        try launch("s_receipts")
        app.swipeDown(velocity: .fast)
        app.swipeDown(velocity: .fast)
        sleep(1)
        let word = words("Some customers").coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 20, dy: 12))
        word.doubleTap()
        XCTAssertTrue(item("Look Up").waitForExistence(timeout: 8), "the system's edit menu")
        save("8-double-tap")
        XCTAssertFalse(item("Quote").exists)
        app.buttons["turn-steps"].firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 300, dy: 8)).tap()
        XCTAssertTrue(item("Look Up").waitForNonExistence(timeout: 8))
        hold(word, for: "Look Up")
        XCTAssertFalse(item("Quote").exists)
    }
}
