import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: side chats, forks, retry and
/// edit. Uses the same variables as `ScreenshotTests`.
@MainActor
final class SideChatTests: XCTestCase {
    private var app: XCUIApplication!
    /// The chat's, or the one of the sheet over it.
    private var field: XCUIElement { app.textViews.matching(identifier: "composer-field").allElementsBoundByIndex.last ?? app.textViews["composer-field"].firstMatch }

    private func launch(_ session: String, lacks: String = "[]", sideModel: String? = nil) throws {
        continueAfterFailure = false
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        try mac("reset")
        try mac("lacks", #"{"features": \#(lacks)}"#)
        if let sideModel { try mac("side-model", #"{"sid":"\#(session)","model":"\#(sideModel)"}"#) }
        if session == "s_pictures" { try mac("pictures") }
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-session", session, "-chat.unsent", "0"]
        app.launch()
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        sleep(2)
    }

    private func mac(_ what: String, _ body: String = "{}") throws {
        let at = try XCTUnwrap(ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:)))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(at.host ?? ""):\(at.port ?? 80)/fixture/\(what)")))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        let done = expectation(description: what)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 40)
    }

    private func words(_ start: String) -> XCUIElement {
        app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@ AND identifier != 'composer-field'", start)).firstMatch
    }

    private func item(_ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND elementType != 1", title)).firstMatch
    }

    private func hold(_ element: XCUIElement, for title: String) {
        for _ in 0 ..< 3 {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).press(forDuration: 1.5)
            if item(title).waitForExistence(timeout: 8) { return }
        }
        XCTFail("holding never offered \(title)")
    }

    private func save(_ name: String) {
        let shot = app.screenshot(), attachment = XCTAttachment(screenshot: shot)
        (attachment.name, attachment.lifetime) = (name, .keepAlways)
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    func testSideModelTitleRefreshesWhenModelsLoad() throws {
        try launch("s_search", sideModel: "gpt-6.3-astra")
        try mac("empty-models", #"{"on":true}"#)
        defer { try? mac("empty-models", #"{"on":false}"#) }
        hold(app.textViews.matching(NSPredicate(format: "label BEGINSWITH 'One gap'")).firstMatch, for: "Ask in side chat")
        item("Ask in side chat").tap()
        let button = app.otherElements["side-chat"].buttons["side-model"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        XCTAssertEqual(button.label, "gpt-6.3-astra")
        try mac("empty-models", #"{"on":false}"#)
        button.tap()
        XCTAssertTrue(item("GPT-5.6").waitForExistence(timeout: 5))
        XCTAssertTrue(button.wait(for: \.label, toEqual: "Astra 6.3", timeout: 5))
    }

    /// The agent works in this chat the whole time.
    func testAskingWithAReplyQuoted() throws {
        try launch("s_search")
        hold(app.textViews.matching(NSPredicate(format: "label BEGINSWITH 'One gap'")).firstMatch, for: "Ask in side chat")
        save("side-1-menu")
        item("Ask in side chat").tap()
        XCTAssertTrue(app.staticTexts["Side chat"].waitForExistence(timeout: 5))
        sleep(1)
        save("side-2-quoted")
        let sheet = app.otherElements["side-chat"]
        let question = sheet.textViews["composer-field"], send = sheet.buttons["composer-send"]
        XCTAssertFalse(send.isEnabled, "a quote alone asks nothing")
        question.typeText("What is retried?")
        send.tap()
        XCTAssertTrue(words("What is retried?").waitForExistence(timeout: 5))
        save("side-3-thinking")
        XCTAssertTrue(words("Only dropped connections").waitForExistence(timeout: 10))
        save("side-4-answer")
        question.tap()
        question.typeText("This one will fail")
        send.tap()
        XCTAssertTrue(app.buttons["Ask again"].waitForExistence(timeout: 10))
        save("side-5-failed")
        app.buttons["Ask again"].tap()
        XCTAssertTrue(app.buttons["Ask again"].waitForNonExistence(timeout: 10))
        app.buttons["side-model"].firstMatch.tap()
        XCTAssertTrue(item("Sonnet 5.5").waitForExistence(timeout: 5))
        save("side-6-model")
        item("Sonnet 5.5").tap()
        XCTAssertTrue(sheet.buttons.matching(NSPredicate(format: "identifier == 'side-model' AND label CONTAINS 'Sonnet 5.5'")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["sheet-close"].tap()
        XCTAssertTrue(app.staticTexts["Side chat"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(words("What is retried?").exists, "none of it is in the chat")
    }

    func testTheCommandAsksAtOnceAndTheAnswerWaits() throws {
        try launch("s_receipts")
        field.tap()
        field.typeText("/bt")
        XCTAssertTrue(app.cells["completion-btw"].waitForExistence(timeout: 5))
        save("side-7-command")
        app.cells["completion-btw"].tap()
        field.typeText("what is retried?")
        app.buttons["composer-send"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Side chat"].waitForExistence(timeout: 5))
        // Away before the answer comes.
        XCUIDevice.shared.press(.home)
        sleep(4)
        app.activate()
        XCTAssertTrue(words("Only dropped connections").waitForExistence(timeout: 15))
        app.buttons["sheet-close"].tap()
        XCTAssertEqual(field.value as? String ?? "", "")
    }

    func testAnOlderMacAndAnotherAgentOfferNeither() throws {
        try launch("s_receipts", lacks: #"["sideChat", "branch"]"#)
        hold(app.textViews.matching(NSPredicate(format: "identifier != 'composer-field'")).allElementsBoundByIndex.last!, for: "Copy")
        XCTAssertFalse(item("Ask in side chat").exists)
        XCTAssertFalse(item("Fork from here").exists)
    }

    func testForkingFromASentMessageWithPictures() throws {
        try launch("s_pictures")
        hold(words("Make [Image 1]"), for: "Fork from here")
        save("fork-1-menu")
        item("Fork from here").tap()
        XCTAssertTrue(app.staticTexts["Tidy the settings page (fork)"].waitForExistence(timeout: 8))
        sleep(1)
        XCTAssertEqual(field.value as? String, "Make [Image 1] look like [Image 2]")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove '")).count, 2)
        save("fork-2-opened")
    }

    func testForkingTheWholeChat() throws {
        try launch("s_receipts")
        app.buttons["Session options"].tap()
        XCTAssertTrue(item("Fork").waitForExistence(timeout: 5))
        save("fork-3-whole")
        item("Fork").tap()
        XCTAssertTrue(app.staticTexts["Customers get two receipts (fork)"].waitForExistence(timeout: 8))
        app.buttons["Sessions"].tap()
        sleep(1)
        save("fork-4-sidebar")
    }

    func testEditingASentMessage() throws {
        try launch("s_pictures")
        hold(words("Make [Image 1]"), for: "Edit")
        item("Edit").tap()
        XCTAssertTrue(app.staticTexts["Edit message"].waitForExistence(timeout: 5))
        sleep(1)
        save("edit-1-sheet")
        field.typeText(" please")
        app.buttons.matching(identifier: "composer-send").allElementsBoundByIndex.last?.tap()
        XCTAssertTrue(app.staticTexts["Edit message"].waitForNonExistence(timeout: 8))
        XCTAssertTrue(words("Make [Image 1] look like [Image 2] please").waitForExistence(timeout: 8))
        save("edit-2-sent")
    }
}
