import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: answering and replying, end
/// to end. Uses the same variable as `ScreenshotTests`.
@MainActor
final class ChatFlowTests: XCTestCase {
    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        let app = XCUIApplication()
        // Every folder open, whatever an earlier run left behind.
        app.launchArguments = ["-endpoint", link, "-sidebar.closedProjects", "()"] + arguments
        app.launch()
        return app
    }

    /// Does something on the made-up Mac while the app watches.
    private func change(_ session: String, _ what: String, _ body: String) throws {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:)))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(link.host ?? ""):\(link.port ?? 80)/api/session/\(session)/\(what)")))
        request.httpMethod = "POST"
        request.setValue(link.queryItems?.first?.value, forHTTPHeaderField: "X-Diri-Token")
        request.httpBody = Data(body.utf8)
        let done = expectation(description: "changed")
        URLSession.shared.dataTask(with: request) { _, response, _ in
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
    }

    private func keep(_ app: XCUIApplication) {
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.lifetime = .keepAlways
        add(picture)
    }

    func testAllowFromTheSidebar() throws {
        let app = try launch()
        let row = app.descendants(matching: .any)["session-row-s_migrate"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let allow = app.buttons["allow"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 10))
        allow.tap()
        XCTAssertTrue(allow.waitForNonExistence(timeout: 10), "the request stays answered")
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value CONTAINS 'Allowed'")).firstMatch.waitForExistence(timeout: 10))
    }

    func testDraggingTheSheetShowsTheSidebar() throws {
        let app = try launch(["-session", "s_receipts"])
        let menu = app.buttons["session-menu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.45))
            .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.45)), withVelocity: .fast, thenHoldForDuration: 0)
        let row = app.descendants(matching: .any)["session-row-s_tax"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.staticTexts["Round tax per line, not per order"].firstMatch.waitForExistence(timeout: 5))
    }

    func testFilteringByProject() throws {
        let app = try launch()
        let filter = app.descendants(matching: .any)["project-filter"].firstMatch
        XCTAssertTrue(filter.waitForExistence(timeout: 10))
        filter.tap()
        let all = app.buttons["All projects"].firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 10))
        // A change on the Mac must not close the open menu.
        try change("s_rss", "settle", #"{"settled":true}"#)
        sleep(2)
        XCTAssertTrue(all.exists, "the menu stays open")
        keep(app)
        app.buttons.matching(NSPredicate(format: "label == 'tidepool' AND NOT identifier BEGINSWITH 'project-'")).firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["session-row-s_tax"].firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["session-row-s_search"].firstMatch.exists)
    }

    func testStartingAChat() throws {
        let app = try launch()
        app.descendants(matching: .any)["new-session"].firstMatch.tap()
        let field = app.textViews["composer-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        field.typeText("Show delivery dates")
        app.buttons["composer-send"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Show delivery dates'")).firstMatch.waitForExistence(timeout: 10), "the new chat opens")
    }

    func testReplyArrives() throws {
        let app = try launch(["-session", "s_receipts"])
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        field.typeText("Send the correction email too")
        app.buttons["composer-send"].tap()
        let mine = app.textViews.matching(NSPredicate(format: "value == 'Send the correction email too'"))
        XCTAssertTrue(mine.firstMatch.waitForExistence(timeout: 5))
        let reply = app.textViews.matching(NSPredicate(format: "value CONTAINS 'everything passes'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 20))
        XCTAssertEqual(mine.count, 1)
    }

    func testQuestionIsAnswered() throws {
        let app = try launch(["-session", "s_palette"])
        let option = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Only bright ones'")).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 10))
        option.tap()
        XCTAssertTrue(option.waitForNonExistence(timeout: 10))
    }

    func testARefusedMessageShowsTheMacsSentence() throws {
        let app = try launch(["-session", "d1_busy"])
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        field.typeText("Carry on")
        app.buttons["composer-send"].tap()
        let sentence = app.staticTexts["This conversation is running in another app on your Mac. Close it there first."]
        XCTAssertTrue(sentence.waitForExistence(timeout: 10))
        keep(app)
        sleep(4)
        XCTAssertTrue(sentence.exists, "it is not tried again by itself")
        app.buttons["Remove"].firstMatch.tap()
        XCTAssertTrue(sentence.waitForNonExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "Carry on")
    }

    func testARefusedTerminalShowsTheMacsSentence() throws {
        let app = try launch(["-session", "r:d1_shell"])
        let sentence = app.staticTexts["terminal-reconnecting"]
        XCTAssertTrue(sentence.waitForExistence(timeout: 10))
        XCTAssertEqual(sentence.label, "Diri on your Mac is missing its files for build-box. Install Diri again to fix it.")
        keep(app)
    }

    func testSwipingAShellScrollsItsHistory() throws {
        let app = try launch(["-session", "s_logs"])
        let terminal = app.descendants(matching: .any)["terminal-text"].firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 10))
        func top() -> Int { Int((terminal.value as? String ?? "").split(separator: " ").dropFirst().first ?? "") ?? -1 }
        let filled = expectation(for: NSPredicate { _, _ in MainActor.assumeIsolated { top() > 500 } }, evaluatedWith: nil)
        wait(for: [filled], timeout: 10)
        let before = top()
        terminal.swipeDown(velocity: .fast)
        sleep(2)
        XCTAssertLessThan(top(), before - 10)
        keep(app)
    }

    func testStartingAnAgentInItsTerminal() throws {
        let app = try launch()
        app.descendants(matching: .any)["new-session"].firstMatch.tap()
        let terminal = app.buttons["new-terminal"].firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 10))
        terminal.tap()
        let claude = app.buttons["Claude Code"].firstMatch
        XCTAssertTrue(claude.waitForExistence(timeout: 10))
        keep(app)
        claude.tap()
        XCTAssertTrue(app.descendants(matching: .any)["terminal-text"].firstMatch.waitForExistence(timeout: 10), "it opens as a terminal, not a chat")
        keep(app)
    }
}
