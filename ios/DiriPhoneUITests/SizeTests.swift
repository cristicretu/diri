import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: the app as the window changes
/// size under it (turning the device, narrowing an iPad window) and with a
/// hardware keyboard. Runs on any simulator; what each size should show is
/// worked out from the window's width, as the app does.
/// `TEST_RUNNER_DIRI_SHOTS_DIR` also saves each step as a PNG.
@MainActor
final class SizeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
    }

    override func tearDown() async throws {
        app?.terminate()
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
    }

    private func launch(_ arguments: [String] = [], hears: String? = nil, speechSeconds: Double? = nil) throws {
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        try mac("reset")
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-sidebar.closedProjects", "()", "-forgetNotes"] + arguments
        if let hears { app.launchEnvironment["DIRI_VOICE_TEST_TRANSCRIPT"] = hears }
        if let speechSeconds { app.launchEnvironment["DIRI_VOICE_TEST_SPEECH_SECONDS"] = String(speechSeconds) }
        app.launch()
    }

    private func mac(_ what: String) throws {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:)))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(link.host ?? ""):\(link.port ?? 80)/fixture/\(what)")))
        request.httpMethod = "POST"
        let done = expectation(description: what)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 10)
    }

    // MARK: - What is on screen

    private var field: XCUIElement { app.textViews["composer-field"].firstMatch }
    private var draft: String { field.value as? String ?? "" }
    /// A sidebar row that is never the open chat.
    private var row: XCUIElement { app.descendants(matching: .any)["session-row-s_tax"].firstMatch }
    private var title: XCUIElement { app.staticTexts.matching(identifier: "session-title").matching(NSPredicate(format: "label == 'Customers get two receipts'")).firstMatch }

    /// Side by side from 648 pt of usable width, as `ShellLayout` decides at
    /// the standard text size.
    private var wide: Bool { app.windows.firstMatch.frame.width - sideInsets >= 648 }
    /// A phone on its side gives the camera and the home bar room.
    private var sideInsets: CGFloat {
        let frame = app.windows.firstMatch.frame
        return frame.width > frame.height && frame.height < 500 ? 124 : 0
    }

    private func onScreen(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame, window = app.windows.firstMatch.frame
        // A row of the sidebar behind the chat is in the window but covered.
        if element.elementType == .textView { return window.insetBy(dx: 0, dy: 60).intersects(frame) && !frame.isEmpty }
        return window.intersects(frame) && element.isHittable
    }

    private func turn(_ orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        settle(1.5)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func type(_ words: String) {
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        field.typeText(words)
    }

    /// The layout the window's width calls for: the sidebar beside the chat,
    /// or put away behind it.
    private func checkArrangement(_ step: String, file: StaticString = #filePath, line: UInt = #line) {
        if wide {
            XCTAssertTrue(onScreen(row), "\(step): the sidebar stays beside the chat", file: file, line: line)
        } else {
            XCTAssertFalse(onScreen(row), "\(step): the chat stays in front", file: file, line: line)
        }
    }

    // MARK: - Turning

    func testTurningMidChatKeepsYourPlace() throws {
        try launch(["-session", "s_receipts"])
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        type("Keep this draft")
        // Away from the latest message: the question at the top of the chat.
        let question = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'Some customers get the same receipt twice'")).firstMatch
        let chat = app.scrollViews["chat"].firstMatch
        for _ in 0 ..< 4 where !onScreen(question) { chat.swipeDown() }
        XCTAssertTrue(onScreen(question), "scrolled up to the question")
        checkArrangement("upright")
        // A chat that fits the screen has no place to keep but its end.
        let latest = app.textViews.matching(NSPredicate(format: "value CONTAINS 'All 48 tests in'")).firstMatch
        let place = onScreen(latest) ? latest : question
        save("turn-portrait")

        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight, .portrait] {
            turn(orientation)
            let step = "\(orientation == .portrait ? "upright" : "on its side")"
            XCTAssertTrue(title.exists, "\(step): the same chat")
            XCTAssertEqual(draft, "Keep this draft", "\(step): the draft")
            XCTAssertTrue(onScreen(place), "\(step): the place in the chat")
            checkArrangement(step)
            if orientation == .landscapeLeft { save("turn-landscape") }
        }
    }

    func testTurningKeepsWhatIsOpenOverTheChat() throws {
        try launch(["-session", "s_receipts"])
        let changes = app.buttons["open-changes"].firstMatch
        XCTAssertTrue(changes.waitForExistence(timeout: 10))
        changes.tap()
        let sheet = app.staticTexts["Changes"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        save("changes-portrait")
        turn(.landscapeLeft)
        XCTAssertTrue(sheet.exists, "the changes stay open")
        save("changes-landscape")
        turn(.portrait)
        XCTAssertTrue(sheet.exists)
        app.swipeDown(velocity: .fast)
        if sheet.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.02)).tap() }
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "the sheet closes")

        let preview = app.buttons["open-preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        preview.tap()
        let page = app.webViews.firstMatch.staticTexts["Spring collection, 24 items."]
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        turn(.landscapeLeft)
        XCTAssertTrue(page.exists, "the preview stays open")
        XCTAssertEqual(app.buttons["preview-address"].value as? String, "localhost:5173/")
        XCTAssertTrue(onScreen(app.buttons["preview-close"]), "its close button clear of the edges")
        save("preview-landscape")
        turn(.portrait)
        XCTAssertTrue(page.exists)
        app.buttons["preview-close"].tap()
        XCTAssertTrue(changes.waitForExistence(timeout: 5))
    }

    func testTurningKeepsVoiceModeOn() throws {
        let words = "Mail the customers who got two"
        try launch(["-session", "s_receipts"], hears: words, speechSeconds: 40)
        let voice = app.buttons["voice-mode"].firstMatch
        XCTAssertTrue(voice.waitForExistence(timeout: 10))
        voice.tap()
        let line = app.descendants(matching: .any)["voice-state"].firstMatch
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Listening'"), object: line)], timeout: 10) == .completed)
        turn(.landscapeLeft)
        XCTAssertNotEqual(voice.value as? String, "Off", "still on after turning")
        XCTAssertTrue(onScreen(line), "and still saying what it hears")
        save("voice-landscape")
        turn(.portrait)
        XCTAssertNotEqual(voice.value as? String, "Off")
        voice.tap()
    }

    // MARK: - Resizing an iPad window

    /// Drags the window's bottom right corner until the window is about
    /// `width` × `height`, as someone resizing it next to another app would.
    /// Only an iPad window has one. Returns the size it ended up.
    @discardableResult
    private func resize(width: CGFloat, height: CGFloat? = nil) -> CGSize {
        for _ in 0 ..< 3 {
            let frame = app.windows.firstMatch.frame
            let goal = CGSize(width: width, height: height ?? frame.height)
            if abs(frame.width - goal.width) < 12, abs(frame.height - goal.height) < 12 { break }
            let corner = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.width - 4, dy: frame.height - 4))
            let to = corner.withOffset(CGVector(dx: goal.width - frame.width, dy: goal.height - frame.height))
            corner.press(forDuration: 0.6, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4)
            settle(1.5)
        }
        return app.windows.firstMatch.frame.size
    }

    /// Runs last (by name): iPadOS keeps a window's size across launches,
    /// and a window as tall as the screen cannot be dragged larger again.
    func testWindowResizedKeepsYourPlace() throws {
        try launch(["-session", "s_receipts"])
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("A window that can be resized is an iPad's.")
        }
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        settle(1)
        // Typing is left out: the on-screen keyboard covers the corner.
        let start = app.windows.firstMatch.frame.width
        guard start > 900 else { throw XCTSkip("The window starts small (\(start) pt); erase the simulator to run this.") }
        checkArrangement("full screen")
        let question = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'Some customers get the same receipt twice'")).firstMatch

        for goal: CGFloat in [669, 375] {
            let size = resize(width: goal)
            guard size.width < start - 100 else { continue }
            XCTAssertTrue(title.exists, "\(Int(size.width)) pt: the same chat")
            XCTAssertTrue(onScreen(question), "\(Int(size.width)) pt: the place in it")
            checkArrangement("\(Int(size.width)) pt")
            save("window-\(Int(size.width))")
        }
        let narrow = app.windows.firstMatch.frame.width
        guard narrow < 600 else { throw XCTSkip("The window did not narrow (\(start) → \(narrow)).") }

        // The sidebar is a drawer now.
        app.buttons["show-sessions"].firstMatch.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        settle(0.6)
        XCTAssertTrue(onScreen(row), "the drawer opens")
        save("window-narrow-sidebar")
        app.descendants(matching: .any)["Close sidebar"].firstMatch.tap()
        settle(0.8)
        XCTAssertFalse(onScreen(row), "the drawer closes")
        XCTAssertTrue(title.exists)
    }

    // MARK: - A hardware keyboard

    func testHardwareKeyboardShortcuts() throws {
        try launch(["-session", "s_receipts"])
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        settle(1)
        // Before anything is tapped.
        app.typeKey("k", modifierFlags: .command)
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5), "⌘K searches")
        app.buttons["search-close"].firstMatch.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        app.typeKey("k", modifierFlags: .command)
        XCTAssertTrue(search.waitForExistence(timeout: 5), "⌘K again, after closing")
        app.buttons["search-close"].firstMatch.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(search.waitForExistence(timeout: 5), "so does ⌘F")
        app.buttons["search-close"].firstMatch.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))

        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: .command)
        XCTAssertTrue(title.waitForNonExistence(timeout: 5), "⌘↓ moves to the next session")
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: .command)
        XCTAssertTrue(title.waitForExistence(timeout: 5), "⌘↑ comes back")
        app.typeKey("]", modifierFlags: .command)
        XCTAssertTrue(title.waitForNonExistence(timeout: 5), "so does ⌘]")
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(title.waitForExistence(timeout: 5))

        // From inside the field too.
        type("a draft")
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(app.buttons["new-project"].waitForExistence(timeout: 5), "⌘N starts a session")
    }

    /// Return, Shift-Return and Esc are keys a hardware keyboard sends as
    /// keys; XCUITest types them through the on-screen keyboard unless the
    /// simulator has a hardware keyboard attached, and then they are only text.
    func testReturnSendsAndEscCloses() throws {
        try launch(["-session", "s_receipts"])
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        type("first line")
        field.typeKey(XCUIKeyboardKey.return, modifierFlags: .shift)
        field.typeText("second line")
        guard draft.contains("\n") else {
            throw XCTSkip("No hardware keyboard in this simulator: Shift-Return arrived as text (\(draft.debugDescription)). Covered by ShellLayoutTests.")
        }
        XCTAssertEqual(draft, "first line\nsecond line", "Shift-Return starts a new line")
        field.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let sent = app.textViews.matching(NSPredicate(format: "value == 'first line\nsecond line' AND identifier != 'composer-field'"))
        XCTAssertTrue(sent.firstMatch.waitForExistence(timeout: 5), "Return sends")
        XCTAssertEqual(draft, "", "and empties the field")
        app.typeKey("k", modifierFlags: .command)
        let search = app.textFields["search-field"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(search.waitForNonExistence(timeout: 5), "Esc closes it")
    }

    func testShortcutsAreListed() throws {
        try launch(["-session", "s_receipts"])
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        var listed = false
        XCUIElement.perform(withKeyModifiers: .command) {
            settle(2)
            listed = app.descendants(matching: .any)["New session"].exists || XCUIApplication(bundleIdentifier: "com.apple.springboard").descendants(matching: .any)["New session"].exists
            save("shortcuts")
        }
        if !listed { throw XCTSkip("Holding ⌘ shows no shortcut list in this simulator.") }
    }

    // MARK: - Pictures

    /// The chat upright and on its side, for review; nothing typed.
    func testScreens() throws {
        try launch(["-session", "s_receipts"])
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        settle(2)
        save("screen-portrait")
        if !wide {
            app.buttons["show-sessions"].firstMatch.tap()
            settle(1)
            save("screen-portrait-sidebar")
            app.descendants(matching: .any)["Close sidebar"].firstMatch.tap()
            settle(1)
        }
        turn(.landscapeLeft)
        settle(1)
        save("screen-landscape")
    }

    private func save(_ name: String) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] else { return }
        let device = (ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? "device")
            .lowercased().replacingOccurrences(of: " ", with: "-")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(device)-\(name).png"))
    }
}
