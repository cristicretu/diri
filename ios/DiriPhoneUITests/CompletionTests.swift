import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: "/" commands, ":" skills
/// and "@" files in a chat and in a new one. Uses the same variables as `ScreenshotTests`.
@MainActor
final class CompletionTests: XCTestCase {
    private var app: XCUIApplication!
    private var field: XCUIElement { app.textViews["composer-field"].firstMatch }

    private func launch(_ session: String? = "s_receipts", lacks: String = "[]") throws {
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        try mac("reset")
        try mac("lacks", #"{"features": \#(lacks)}"#)
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-forgetNotes", "-newTask.draft", "", "-newTask.model", "claude-opus-5-5",
                               "-newTask.folder", "/Users/sam/code/storefront"] + (session.map { ["-session", $0] } ?? [])
        app.launch()
        if session == nil { app.descendants(matching: .any)["new-session"].firstMatch.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        // Another suite can leave a draft: sent, it is out of the way.
        if let left = field.value as? String, !left.isEmpty { sendWhatIsLeft() }
    }

    /// Drafts are kept: what is left in the field is sent, so the next test
    /// starts with an empty one.
    override func tearDown() async throws {
        if app?.state == .runningForeground, let left = field.value as? String, !left.isEmpty { sendWhatIsLeft() }
    }

    private func sendWhatIsLeft() {
        app.buttons["composer-send"].tap()
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '' OR value == nil"), object: field)], timeout: 5) == .completed)
    }

    private func mac(_ what: String, _ body: String = "{}") throws {
        let at = try XCTUnwrap(ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:)))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(at.host ?? ""):\(at.port ?? 80)/fixture/\(what)")))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        let done = expectation(description: what)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 10)
    }

    private func row(_ name: String) -> XCUIElement { app.cells["completion-\(name)"].firstMatch }

    private func reads(_ text: String) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", text), object: field)], timeout: 10) == .completed
    }

    private let instructions = "Deploy the storefront:\n\n1. Run `pnpm test` and stop if anything fails.\n2. Deploy to staging and run the smoke tests.\n3. Ask me before going to production."

    func testChoosingACommandInAChat() throws {
        try launch()
        field.typeText("/")
        XCTAssertTrue(row("review").waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(row("review").frame.maxY, field.frame.minY, "over the message field")
        save("chat-commands")
        field.typeText("re")
        XCTAssertTrue(row("init").waitForNonExistence(timeout: 3))
        XCTAssertTrue(row("store:refund").exists)
        save("chat-commands-filtered")
        row("review").tap()
        XCTAssertTrue(reads("/review "))
        XCTAssertTrue(row("review").waitForNonExistence(timeout: 3))
        field.typeText("main")
        XCTAssertTrue(reads("/review main"), "the cursor is after the space, and the keyboard still up")
        app.buttons["composer-send"].tap()
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value == '/review main'")).firstMatch.waitForExistence(timeout: 5), "sent as it reads")
    }

    func testExpandingASkillInAChat() throws {
        try launch()
        field.typeText("Before lunch, :de")
        XCTAssertTrue(row("deploy").waitForExistence(timeout: 5))
        save("chat-skills")
        try mac("slow", #"{"path": "/api/session/s%5Freceipts/skills/expand", "seconds": 6}"#)
        row("deploy").tap()
        XCTAssertEqual(row("deploy").value as? String, "Loading")
        save("chat-skill-loading")
        XCTAssertTrue(reads("Before lunch, " + instructions))
        XCTAssertTrue(row("deploy").waitForNonExistence(timeout: 3))
        field.typeText(" Thanks")
        XCTAssertTrue(reads("Before lunch, " + instructions + " Thanks"), "the cursor is right after it")
        save("chat-skill-expanded")
    }

    func testLinksAndTimesOpenNothing() throws {
        try launch()
        field.typeText("See https://diri.sh/docs at 10:30")
        sleep(1)
        XCTAssertFalse(app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'completion-'")).firstMatch.exists)
    }

    /// Of the keys the list takes, XCUITest sends only the arrows as a
    /// hardware keyboard would; the unit tests press the others.
    func testArrowsMoveThroughTheList() throws {
        try launch()
        field.typeText("/")
        XCTAssertTrue(row("review").waitForExistence(timeout: 5))
        XCTAssertTrue(row("review").isSelected)
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        XCTAssertTrue(row("compact").isSelected)
        XCTAssertFalse(row("review").isSelected)
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        XCTAssertTrue(row("review").isSelected)
    }

    func testTheListGoesWithTheKeyboard() throws {
        try launch()
        field.typeText("/")
        XCTAssertTrue(row("review").waitForExistence(timeout: 5))
        // Down from the chat above the list, past the top of the keyboard.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(row("review").waitForNonExistence(timeout: 3))
        XCTAssertTrue(reads("/"))
    }

    func testANewChatFollowsItsModel() throws {
        try launch(nil)
        field.typeText("/")
        XCTAssertTrue(row("review").waitForExistence(timeout: 5))
        save("new-commands")
        XCTAssertTrue(row("compact").exists)
        app.buttons["new-model"].tap()
        app.buttons["GPT-5.6"].firstMatch.tap()
        if !app.keyboards.firstMatch.exists { field.tap() }
        XCTAssertTrue(row("lint").waitForExistence(timeout: 5), "Codex has its own")
        XCTAssertFalse(row("compact").exists)
        row("lint").tap()
        XCTAssertTrue(reads("/lint "))
        field.typeText(":dep")
        XCTAssertTrue(row("deploy").waitForExistence(timeout: 5))
        save("new-skills")
        row("deploy").tap()
        XCTAssertTrue(reads("/lint " + instructions))
    }

    func testMentioningAFileInAChat() throws {
        try launch()
        field.typeText("Look at (@")
        XCTAssertTrue(row("Opus").waitForExistence(timeout: 5))
        save("chat-mentions")
        field.typeText("rec")
        XCTAssertTrue(row("src/receipts/").waitForExistence(timeout: 5))
        XCTAssertFalse(row("Opus").exists)
        save("chat-mentions-files")
        row("src/receipts/send.ts").tap()
        XCTAssertTrue(reads("Look at (@src/receipts/send.ts "))
        field.typeText("@mega")
        XCTAssertTrue(app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'completion-packages/'")).firstMatch.waitForExistence(timeout: 5))
        save("chat-mentions-long-path")
    }

    func testMentioningAFileInANewChat() throws {
        try launch(nil)
        field.typeText("@tax")
        XCTAssertTrue(row("src/billing/tax.ts").waitForExistence(timeout: 5))
        save("new-mentions")
        row("src/billing/tax.ts").tap()
        XCTAssertTrue(reads("@src/billing/tax.ts "))
    }

    func testAnAddressOpensNothing() throws {
        try launch()
        field.typeText("mail sam@src")
        sleep(1)
        XCTAssertFalse(app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'completion-'")).firstMatch.exists)
    }

    func testAnOlderMacOffersNothing() throws {
        try launch(lacks: #"["skills", "mentions"]"#)
        field.typeText("/")
        sleep(2)
        XCTAssertFalse(row("review").exists)
        save("older-mac")
        field.typeText("review")
        app.buttons["composer-send"].tap()
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value == '/review'")).firstMatch.waitForExistence(timeout: 5))
    }

    private func save(_ name: String) {
        Thread.sleep(forTimeInterval: 0.5)
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }
}
