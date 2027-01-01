import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: answering and replying, end
/// to end. Uses the same variable as `ScreenshotTests`.
@MainActor
final class ChatFlowTests: XCTestCase {
    private func fixtureLink() throws -> String {
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        return link
    }

    private func launch(_ arguments: [String] = [], hears: String? = nil, speechSeconds: Double? = nil) throws -> XCUIApplication {
        let link = try fixtureLink()
        let app = XCUIApplication()
        // Every folder open, whatever an earlier run left behind.
        app.launchArguments = ["-endpoint", link, "-sidebar.closedProjects", "()"] + (arguments.contains("-keepNotes") ? [] : ["-forgetNotes"]) + arguments
        if let hears { app.launchEnvironment["DIRI_VOICE_TEST_TRANSCRIPT"] = hears }
        if let speechSeconds { app.launchEnvironment["DIRI_VOICE_TEST_SPEECH_SECONDS"] = String(speechSeconds) }
        app.launch()
        return app
    }

    /// Plays the Mac's part.
    private func mac(_ what: String, _ body: String = "{}") throws {
        let link = try XCTUnwrap(URLComponents(string: fixtureLink()))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(link.host ?? ""):\(link.port ?? 80)/fixture/\(what)")))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        let done = expectation(description: what)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 10)
    }

    /// The speech permission, the first time.
    private func allow(_ app: XCUIApplication) {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 3) { alert.buttons["Allow"].tap() }
    }

    func testConnectingAMac() throws {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"])
        let app = XCUIApplication()
        app.launchArguments = ["-unpaired"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Connect your Mac"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing-close"].exists)
        keep(app)
        app.buttons["pairing-scan"].tap() // no camera here: it says what to do instead
        XCTAssertTrue(app.staticTexts["pairing-error"].waitForExistence(timeout: 5))
        keep(app)
        paste("shopping list", into: app)
        XCTAssertTrue(app.staticTexts["pairing-error"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["pairing-error"].label.contains("no pairing link"))
        paste(link.replacingOccurrences(of: "token=", with: "token=old"), into: app)
        let old = NSPredicate(format: "label CONTAINS 'no longer works'")
        XCTAssertTrue(app.staticTexts.matching(old).firstMatch.waitForExistence(timeout: 10))
        keep(app)
        // A Mac that never answers can be given up on.
        paste("http://10.255.255.1:7380/?token=x", into: app)
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5))
        keep(app)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["pairing-scan"].waitForExistence(timeout: 5))
        paste(link, into: app)
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 15), "connected: the sessions")
        app.buttons["settings"].tap()
        app.buttons["Connect a Mac…"].tap()
        XCTAssertTrue(app.staticTexts["Connect another Mac"].waitForExistence(timeout: 5))
        sleep(1)
        keep(app)
        app.buttons["pairing-close"].tap()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
    }

    func testOpeningAFolder() throws {
        let app = try launch()
        app.descendants(matching: .any)["new-session"].firstMatch.tap()
        XCTAssertTrue(app.buttons["new-project"].waitForExistence(timeout: 10))
        app.buttons["new-project"].tap()
        app.buttons["Open folder…"].tap()
        XCTAssertTrue(app.buttons["folder-tidepool"].waitForExistence(timeout: 5))
        keep(app)
        app.buttons["folder-tidepool"].tap()
        XCTAssertTrue(app.buttons["Use tidepool"].waitForExistence(timeout: 5))
        app.buttons["Use tidepool"].tap()
        XCTAssertTrue(wait(for: app.buttons["new-project"], toSay: "tidepool"))
    }

    private func wait(for element: XCUIElement, toSay label: String) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)], timeout: 5) == .completed
    }

    /// Opens the first page and pastes `words`: the simulator can't show the
    /// question iOS asks before a paste.
    /// Needs no Mac: nothing answers at the address.
    func testEnteringAnAddress() {
        let app = XCUIApplication()
        app.launchArguments = ["-unpaired"]
        app.launch()
        XCTAssertTrue(app.buttons["pairing-address"].waitForExistence(timeout: 10))
        app.buttons["pairing-address"].tap()
        let address = app.textFields["pairing-address-field"], link = app.textFields["pairing-link-field"]
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["pairing-paste"].exists)
        sleep(1)
        keep(app)
        app.typeText("10.255.255.1:99999\n") // Next: the link
        app.typeText("http://127.0.0.1:7380/?token=x\n") // Go
        let problem = app.staticTexts["pairing-error"]
        XCTAssertTrue(problem.waitForExistence(timeout: 5))
        XCTAssertTrue(problem.label.contains("An address looks like"))
        if app.keyboards.firstMatch.exists { // a simulator can hide it
            for part in [problem, app.buttons["pairing-connect"], app.buttons["pairing-back"]] {
                XCTAssertLessThanOrEqual(part.frame.maxY, app.keyboards.firstMatch.frame.minY)
            }
        }
        keep(app)
        address.tap()
        address.buttons.firstMatch.tap() // Clear text
        address.typeText("10.255.255.1:7380")
        keep(app)
        app.buttons["pairing-connect"].tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5))
        keep(app)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["pairing-connect"].waitForExistence(timeout: 5))
        XCTAssertEqual(address.value as? String, "10.255.255.1:7380", "what was typed stays")
        app.buttons["pairing-back"].tap()
        XCTAssertTrue(app.buttons["pairing-paste"].waitForExistence(timeout: 5))
        sleep(1)
        keep(app)
    }

    private func paste(_ words: String, into app: XCUIApplication) {
        app.launchArguments = ["-unpaired", "-clipboard", words]
        app.launch()
        XCTAssertTrue(app.buttons["pairing-paste"].waitForExistence(timeout: 10))
        app.buttons["pairing-paste"].tap()
    }

    func testBreadcrumbsOpen() throws {
        let app = try launch(["-session", "s_shell"])
        XCTAssertTrue(app.buttons["crumb-project"].waitForExistence(timeout: 10))
        keep(app)
        // Started from a chat: that step opens it, folded or not.
        if app.buttons["crumb-parent"].isHittable { app.buttons["crumb-parent"].tap() } else {
            app.buttons["crumbs-hidden"].tap()
            app.buttons["Customers get two receipts"].firstMatch.tap()
        }
        XCTAssertTrue(app.staticTexts["Customers get two receipts"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["composer-field"].waitForExistence(timeout: 5))
        keep(app)
        app.buttons["crumb-project"].tap()
        let project = app.buttons["new-project"]
        XCTAssertTrue(project.waitForExistence(timeout: 5), "the project starts a session there")
        XCTAssertEqual(project.label, "storefront")
        keep(app)
    }

    func testDictatingIntoAChat() throws {
        let app = try launch(["-session", "s_receipts"], hears: "and mail the customers who got two")
        let field = app.textViews["composer-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        field.typeText("Ship it")
        app.buttons["dictate"].tap()
        allow(app)
        XCTAssertTrue(app.buttons["dictation-done"].waitForExistence(timeout: 5))
        let whole = "Ship it and mail the customers who got two"
        XCTAssertTrue(wait(for: field, toRead: whole))
        sleep(2)
        keep(app)
        app.buttons["dictation-cancel"].tap()
        XCTAssertTrue(wait(for: field, toRead: "Ship it"), "cancel puts the message back")
        app.buttons["dictate"].tap()
        XCTAssertTrue(wait(for: field, toRead: whole))
        app.buttons["dictation-done"].tap()
        XCTAssertTrue(app.buttons["dictate"].waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, whole, "the words stay, unsent")
        app.buttons["composer-send"].tap()
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value == %@", whole)).firstMatch.waitForExistence(timeout: 5))
    }

    // MARK: - Voice mode
    //
    // The simulator has no recogniser and these runs stay silent: what is
    // "heard" is scripted, one utterance per listen, and reading aloud is a
    // timed stand-in. The state line says what voice mode is doing, and its
    // value is the text being read.

    private func voiceLine(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["voice-state"].firstMatch
    }

    private func wait(_ app: XCUIApplication, says label: String, reading: String? = nil, timeout: TimeInterval = 15) -> Bool {
        var format = "label == %@"
        var arguments: [Any] = [label]
        if let reading {
            format += " AND value CONTAINS %@"
            arguments.append(reading)
        }
        let line = voiceLine(app)
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format, argumentArray: arguments), object: line)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func turnOnVoice(_ app: XCUIApplication) {
        let button = app.buttons["voice-mode"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertEqual(button.value as? String, "Off")
        button.tap() // scripted hearing asks for no permissions
    }

    func testVoiceModeTalksReadsAndStopsMidSentence() throws {
        try mac("reset")
        let words = "Mail the customers who got two"
        let app = try launch(["-session", "s_receipts"], hears: words + "|Thanks, that is all|", speechSeconds: 6)
        turnOnVoice(app)
        XCTAssertTrue(wait(app, says: "Listening"), "listening as soon as it is on")
        XCTAssertTrue(wait(app, says: words), "the words, as they are heard")
        keep(app)
        XCTAssertTrue(wait(app, says: "Waiting for Opus 5.5"), "quiet while the agent works")
        keep(app)
        // Sent after the pause, once, as a message of its own.
        let mine = app.textViews.matching(NSPredicate(format: "value == %@", words))
        XCTAssertTrue(mine.firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(wait(app, says: "Reading the reply", reading: "everything passes", timeout: 30), "the reply is read")
        keep(app)
        // Then it listens for the answer, which goes the same way.
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value == 'Thanks, that is all'")).firstMatch.waitForExistence(timeout: 20))
        XCTAssertTrue(wait(app, says: "Reading the reply", reading: "everything passes", timeout: 30))
        // Turned off halfway through reading.
        app.buttons["voice-mode"].firstMatch.tap()
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Off'"),
                                                                       object: app.buttons["voice-mode"].firstMatch)], timeout: 5) == .completed)
        XCTAssertFalse(voiceLine(app).isHittable, "the state line goes with it")
        keep(app)
        sleep(4)
        XCTAssertEqual(mine.count, 1, "nothing was sent twice")
        XCTAssertEqual(app.textViews.matching(NSPredicate(format: "value == 'Thanks, that is all'")).count, 1)
        XCTAssertEqual(app.descendants(matching: .any)["composer-field"].firstMatch.value as? String ?? "", "", "nothing left in the field")
    }

    func testVoiceModeAnswersAnApproval() throws {
        try mac("reset")
        let app = try launch(["-session", "s_migrate"], hears: "what is that|allow|", speechSeconds: 6)
        turnOnVoice(app)
        XCTAssertTrue(wait(app, says: "Reading the request", reading: "pnpm db:migrate --env staging"), "the request is read first")
        keep(app)
        XCTAssertTrue(wait(app, says: "Say allow or deny"))
        // Something unclear is kept, never taken as a yes, and asked again.
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'what is that'"), object: field)],
                                       timeout: 15) == .completed, "unclear words are kept as a draft")
        XCTAssertTrue(app.buttons["allow"].firstMatch.exists, "still waiting for a clear answer")
        keep(app)
        // "allow" is clear.
        XCTAssertTrue(app.buttons["allow"].firstMatch.waitForNonExistence(timeout: 20))
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value CONTAINS 'Allowed'")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(wait(app, says: "Reading the reply", reading: "The table is on staging", timeout: 30))
        keep(app)
        app.buttons["voice-mode"].firstMatch.tap()
    }

    func testVoiceModeAnswersAQuestion() throws {
        try mac("reset")
        let app = try launch(["-session", "s_palette"], hears: "Only bright ones.|", speechSeconds: 6)
        turnOnVoice(app)
        XCTAssertTrue(wait(app, says: "Reading the question", reading: "Which photos should dim in dark mode?"))
        keep(app)
        let option = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Only bright ones'")).firstMatch
        XCTAssertTrue(option.waitForNonExistence(timeout: 20), "answered with the option's words")
        XCTAssertTrue(wait(app, says: "Reading the reply", reading: "brightness check", timeout: 30))
        keep(app)
        app.buttons["voice-mode"].firstMatch.tap()
    }

    func testDictatingElsewhere() throws {
        var app = try launch(hears: "Show delivery dates")
        app.descendants(matching: .any)["new-session"].firstMatch.tap()
        XCTAssertTrue(app.buttons["dictate"].waitForExistence(timeout: 10))
        // The page keeps its draft from one launch to the next; this follows it.
        let page = app.textViews["composer-field"].firstMatch
        let before = page.value as? String ?? ""
        app.buttons["dictate"].tap()
        allow(app)
        XCTAssertTrue(wait(for: page, toRead: before.isEmpty ? "Show delivery dates" : before + " Show delivery dates"))
        sleep(1)
        keep(app)
        app = try launch(["-session", "s_shell"], hears: "run the tests again")
        XCTAssertTrue(app.buttons["dictate"].waitForExistence(timeout: 10))
        app.buttons["dictate"].tap()
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(wait(for: field, toRead: "run the tests again"))
        sleep(1)
        keep(app)
        app.buttons["dictation-done"].tap()
        XCTAssertTrue(app.buttons["composer-send"].waitForExistence(timeout: 5))
    }

    private func wait(for element: XCUIElement, toRead text: String) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", text), object: element)], timeout: 8) == .completed
    }

    private func newNote(_ app: XCUIApplication, _ text: String) {
        if !app.buttons["new-note"].exists {
            app.buttons["show-sessions"].firstMatch.tap()
            app.descendants(matching: .any)["new-session"].firstMatch.tap()
        }
        XCTAssertTrue(app.buttons["new-note"].waitForExistence(timeout: 5))
        app.buttons["new-note"].tap()
        let editor = app.textViews["note-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5), "a note opens at once")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "ready to write")
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        keep(app)
        XCTAssertTrue(app.keys.firstMatch.waitForExistence(timeout: 5), "with keys to write on")
        editor.typeText(text)
    }

    func testWritingANote() throws {
        let app = try launch()
        app.descendants(matching: .any)["new-session"].firstMatch.tap()
        newNote(app, "Packing list\nCharger and passport")
        keep(app)
        sleep(3)
        XCTAssertFalse(app.staticTexts["note-save-state"].exists, "the Mac has it")
        // Edited on both sides before either heard of the other: the person chooses.
        let id = try XCTUnwrap(openNote(app))
        try mac("down", #"{"seconds":6}"#)
        try mac("note", ##"{"id":"\##(id)","markdown":"# Packing list\n\nOnly the passport"}"##)
        app.textViews["note-editor"].typeText(" and a book")
        XCTAssertTrue(app.alerts["This note changed on your Mac"].waitForExistence(timeout: 30))
        keep(app)
        app.alerts.buttons["Use the Mac's version"].tap()
        XCTAssertTrue(wait(for: app.textViews["note-editor"], toRead: "# Packing list\n\nOnly the passport"))
    }

    func testATapPlacesTheCursor() throws {
        let app = try launch(["-session", "s_note"])
        let editor = app.textViews["note-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        sleep(1)
        let corner = editor.coordinate(withNormalizedOffset: .zero)
        corner.withOffset(CGVector(dx: 200, dy: 500)).tap()
        editor.typeText("END")
        XCTAssertTrue((editor.value as? String ?? "").trimmingCharacters(in: .newlines).hasSuffix("END"), "below the text: at its end")
        app.buttons["md-hide"].tap()
        sleep(1)
        // A touch, not `tap()`: that one sets the cursor at the start by itself.
        corner.withOffset(CGVector(dx: 200, dy: 500)).tap()
        editor.typeText("AGAIN")
        XCTAssertTrue((editor.value as? String ?? "").trimmingCharacters(in: .newlines).hasSuffix("ENDAGAIN"), "and once more after hiding the keyboard")
        corner.withOffset(CGVector(dx: 250, dy: 34)).tap()
        editor.typeText("TITLE")
        XCTAssertTrue((editor.value as? String ?? "").hasPrefix("# Reading viewTITLE"))
    }

    /// The open note's id, read from its row.
    private func openNote(_ app: XCUIApplication) -> String? {
        app.buttons["show-sessions"].tap()
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'session-row-note-'")).firstMatch
        guard row.waitForExistence(timeout: 5) else { return nil }
        let id = row.identifier.replacingOccurrences(of: "session-row-", with: "")
        keep(app)
        row.tap()
        sleep(1)
        app.textViews["note-editor"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        return id
    }

    func testANoteWrittenWithoutTheMac() throws {
        var app = try launch(["-session", "s_note"])
        XCTAssertTrue(app.textViews["note-editor"].waitForExistence(timeout: 10))
        sleep(2)
        try mac("down", #"{"seconds":45}"#)
        newNote(app, "On the train\nCall the bank")
        XCTAssertTrue(app.staticTexts["note-save-state"].waitForExistence(timeout: 30), "it says where the note is")
        keep(app)
        // Quit and opened again, still without the Mac: both notes are there.
        app.terminate()
        app = try launch(["-keepNotes"])
        let mine = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'session-row-note-'")).firstMatch
        XCTAssertTrue(mine.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["session-row-s_note"].firstMatch.exists)
        keep(app)
        mine.tap()
        XCTAssertTrue(wait(for: app.textViews["note-editor"], toRead: "# On the train\nCall the bank"))
        // The Mac answers again and gets it.
        XCTAssertTrue(app.buttons["show-sessions"].waitForExistence(timeout: 5))
        app.buttons["show-sessions"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["session-row-s_tax"].firstMatch.waitForExistence(timeout: 70))
        mine.tap()
        XCTAssertTrue(app.staticTexts["note-save-state"].waitForNonExistence(timeout: 20))
        app.buttons["show-sessions"].tap()
        XCTAssertTrue(mine.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'On the train'")).count, 1, "once, not twice")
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

    func testModelMenuWaitsForTheList() throws {
        try mac("slow", #"{"path":"/api/models","seconds":6}"#)
        let app = try launch(["-session", "s_receipts"])
        let button = app.buttons["chat-model"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        XCTAssertTrue(app.buttons["Sonnet 5.5"].firstMatch.waitForExistence(timeout: 9))
    }

    func testModelMenuRecoversFromAnEmptyList() throws {
        try mac("reset")
        try mac("empty-models", #"{"on":true}"#)
        defer { try? mac("empty-models", #"{"on":false}"#) }
        let app = try launch(["-session", "s_tide_ci", "-chat.unsent", "0"])
        let button = app.buttons["chat-model"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        let field = app.textViews["composer-field"].firstMatch
        let draft = "Check the build"
        type(draft, into: field, app)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertTrue(button.label.contains("gpt-6.3-astra"))
        XCTAssertTrue(button.isHittable)
        keep(app)
        button.tap()
        let empty = app.buttons["No models available"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        keep(app)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(empty.waitForNonExistence(timeout: 5))
        try mac("empty-models", #"{"on":false}"#)
        button.tap()
        let other = app.buttons["GPT-5.6"].firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        XCTAssertTrue(wait(for: button, toSay: "Astra 6.3"))
        other.tap()
        XCTAssertTrue(button.label.contains("GPT-5.6"))
        XCTAssertEqual(text(field), draft)
    }

    /// The Mac's first scan lists one agent's models before the others'.
    func testModelMenuAsksAgainForTheChatsOwnAgent() throws {
        try mac("reset")
        try mac("models-of", #"{"provider":"claude"}"#)
        defer { try? mac("models-of") }
        let app = try launch(["-session", "s_tide_ci", "-chat.unsent", "0"])
        let button = app.buttons["chat-model"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        let claude = app.buttons["Sonnet 5.5"].firstMatch
        XCTAssertTrue(claude.waitForExistence(timeout: 5), "what is there can be chosen")
        XCTAssertFalse(app.buttons["GPT-5.6"].exists)
        XCTAssertTrue(button.label.contains("gpt-6.3-astra"))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
        XCTAssertTrue(claude.waitForNonExistence(timeout: 5))
        try mac("models-of")
        button.tap()
        XCTAssertTrue(app.buttons["GPT-5.6"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(wait(for: button, toSay: "Astra 6.3"))
    }

    func testChangingTheModel() throws {
        let app = try launch(["-session", "s_receipts"])
        let button = app.buttons["chat-model"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertTrue(button.label.contains("Opus 5.5"))
        button.tap()
        let sonnet = app.buttons["Sonnet 5.5"].firstMatch
        XCTAssertTrue(sonnet.waitForExistence(timeout: 5))
        keep(app)
        sonnet.tap()
        let picked = NSPredicate(format: "label CONTAINS 'Sonnet 5.5'")
        expectation(for: picked, evaluatedWith: button)
        waitForExpectations(timeout: 5)
        // The Mac's list follows, so it stays after the chat reloads.
        sleep(2)
        XCTAssertTrue(button.label.contains("Sonnet 5.5"))
    }

    func testQuestionIsAnswered() throws {
        let app = try launch(["-session", "s_palette"])
        let option = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Only bright ones'")).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 10))
        option.tap()
        XCTAssertTrue(option.waitForNonExistence(timeout: 10))
    }

    /// Three questions, answered in words one at a time: each goes with its
    /// own question, and comes back when you go back to it.
    func testTypedAnswersGoOneQuestionAtATime() throws {
        try mac("reset")
        addTeardownBlock { try? self.mac("reset") }
        try mac("ask", #"{"id": "s_palette"}"#)
        let app = try launch(["-session", "s_palette"])
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(on(app, "Photos · 1 of 3"))
        type("Only the hero photos", into: field, app)
        app.buttons["composer-send"].tap()
        XCTAssertTrue(on(app, "Code · 2 of 3"), "on to the next question")
        XCTAssertEqual(text(field), "")
        XCTAssertTrue(try answers().isEmpty, "nothing sent yet")
        keep(app)
        app.buttons["Back"].tap()
        XCTAssertTrue(on(app, "Photos · 1 of 3"))
        XCTAssertEqual(text(field), "Only the hero photos", "the answer is back, ready to edit")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays up")
        keep(app)
        app.buttons["composer-send"].tap() // unchanged: kept
        XCTAssertTrue(on(app, "Code · 2 of 3"))
        option("Code blocks", app).tap()
        option("Diffs", app).tap()
        app.buttons["question-next"].tap()
        XCTAssertTrue(on(app, "Switch · 3 of 3"))
        add("Fri", to: field) // not sent: stays with this question
        app.buttons["Back"].tap()
        XCTAssertTrue(on(app, "Code · 2 of 3"))
        XCTAssertEqual(text(field), "", "the picks, and nothing typed")
        XCTAssertTrue(option("Diffs", app).isSelected)
        app.buttons["Back"].tap()
        XCTAssertEqual(text(field), "Only the hero photos")
        add(" and avatars", to: field) // edited: replaces the answer
        app.buttons["composer-send"].tap()
        XCTAssertTrue(on(app, "Code · 2 of 3"))
        app.buttons["question-next"].tap()
        XCTAssertTrue(on(app, "Switch · 3 of 3"))
        XCTAssertEqual(text(field), "Fri", "what was typed here comes back, not yet an answer")
        XCTAssertTrue(try answers().isEmpty)
        add("day", to: field)
        app.buttons["composer-send"].tap()
        XCTAssertTrue(option("At sunset", app).waitForNonExistence(timeout: 10))
        XCTAssertEqual(try answers(), [Posted(id: "ask_3", answers: [
            .init(question: Posted.photos, labels: [], text: "Only the hero photos and avatars"),
            .init(question: Posted.code, labels: ["Code blocks", "Diffs"]),
            .init(question: Posted.when, labels: [], text: "Friday"),
        ])])
        XCTAssertEqual(text(field), "")
    }

    /// A typed answer shown again is replaced by a pick, withdrawn when emptied,
    /// sent by Next as edited, and never left behind as a message.
    func testATypedAnswerShownAgain() throws {
        try mac("reset")
        addTeardownBlock { try? self.mac("reset") }
        try mac("ask", #"{"id": "s_palette"}"#)
        let app = try launch(["-session", "s_palette"])
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(on(app, "Photos · 1 of 3"))
        type("Hero only", into: field, app)
        app.buttons["composer-send"].tap()
        add("Diffs, not inline", to: field)
        app.buttons["composer-send"].tap()
        XCTAssertTrue(on(app, "Switch · 3 of 3"))
        app.buttons["Back"].tap()
        // Next on a question answered in words sends what is in the box.
        XCTAssertEqual(text(field), "Diffs, not inline")
        XCTAssertTrue(app.buttons["question-next"].isEnabled)
        add(" either", to: field)
        app.buttons["question-next"].tap()
        XCTAssertTrue(on(app, "Switch · 3 of 3"))
        app.buttons["Back"].tap()
        XCTAssertEqual(text(field), "Diffs, not inline either")
        // Emptied: that answer is withdrawn, so it is never sent unseen.
        clear(field)
        XCTAssertEqual(text(field), "")
        XCTAssertFalse(app.buttons["question-next"].isEnabled)
        option("Inline code", app).tap()
        app.buttons["question-next"].tap()
        app.buttons["Back"].tap()
        app.buttons["Back"].tap()
        XCTAssertTrue(on(app, "Photos · 1 of 3"))
        XCTAssertEqual(text(field), "Hero only")
        // A pick replaces the typed answer and takes it out of the composer.
        option("All of them", app).tap()
        XCTAssertTrue(on(app, "Code · 2 of 3"))
        XCTAssertEqual(text(field), "")
        app.buttons["Back"].tap()
        XCTAssertEqual(text(field), "", "the pick is the answer now")
        XCTAssertTrue(option("All of them", app).isSelected)
        // Another chat and back: the text is not that chat's draft, and comes back with the card.
        app.buttons["composer-send"].tap() // nothing to send: stays
        option("All of them", app).tap()
        XCTAssertTrue(on(app, "Code · 2 of 3"))
        add("Every block", to: field)
        open("s_receipts", app)
        open("s_palette", app)
        XCTAssertTrue(on(app, "Code · 2 of 3"))
        XCTAssertEqual(text(field), "Every block")
        keep(app)
        // Withdrawn while another chat is shown: nothing is left behind.
        open("s_receipts", app)
        try mac("ask", #"{"id": "s_palette", "ask": null}"#)
        open("s_palette", app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue(option("Inline code", app).waitForNonExistence(timeout: 5))
        XCTAssertEqual(text(field), "", "the card's words left with it")
        XCTAssertEqual(try answers(), [], "and nothing was sent")
    }

    /// Words already in the composer are the person's; the card's own words
    /// leave with it however it goes.
    func testTheCardsWordsLeaveWithIt() throws {
        try mac("reset")
        addTeardownBlock { try? self.mac("reset") }
        try mac("ask", #"{"id": "s_palette", "ask": null}"#)
        let app = try launch(["-session", "s_palette"])
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        type("Also check the icons", into: field, app)
        try mac("ask", #"{"id": "s_palette"}"#)
        XCTAssertTrue(on(app, "Photos · 1 of 3"))
        option("All of them", app).tap()
        XCTAssertTrue(on(app, "Code · 2 of 3"))
        XCTAssertEqual(text(field), "Also check the icons", "never moved")
        app.buttons["Back"].tap()
        XCTAssertEqual(text(field), "Also check the icons")
        app.buttons["Dismiss"].tap()
        XCTAssertTrue(option("All of them", app).waitForNonExistence(timeout: 10))
        XCTAssertEqual(text(field), "Also check the icons", "or deleted")
        XCTAssertEqual(try answers(), [Posted(id: "ask_3", dismiss: true)])
        settle(app)

        // Dismissed: the card's words go too.
        clear(field)
        try mac("ask", #"{"id": "s_palette"}"#)
        XCTAssertTrue(on(app, "Photos · 1 of 3"))
        add("Hero only", to: field)
        app.buttons["composer-send"].tap()
        app.buttons["Back"].tap()
        XCTAssertEqual(text(field), "Hero only")
        app.buttons["Dismiss"].tap()
        XCTAssertTrue(option("All of them", app).waitForNonExistence(timeout: 10))
        XCTAssertEqual(text(field), "")
        settle(app)

        // Replaced by another question: the words go, and the new one starts at its start.
        try mac("ask", #"{"id": "s_palette"}"#)
        XCTAssertTrue(on(app, "Photos · 1 of 3"))
        add("Hero only", to: field)
        app.buttons["composer-send"].tap()
        app.buttons["Back"].tap()
        XCTAssertEqual(text(field), "Hero only")
        try mac("ask", #"{"id": "s_palette", "ask": {"id": "ask_4", "questions": [{"question": "Keep the old palette?", "options": [{"label": "Yes"}, {"label": "No"}]}]}}"#)
        XCTAssertTrue(option("Yes", app).waitForExistence(timeout: 10))
        XCTAssertEqual(text(field), "")
        // A single question still takes typed words at once.
        add("Only for print", to: field)
        app.buttons["composer-send"].tap()
        XCTAssertTrue(option("Yes", app).waitForNonExistence(timeout: 10))
        XCTAssertEqual(try answers().last, Posted(id: "ask_4", answers: [.init(question: "Keep the old palette?", labels: [], text: "Only for print")]))
        XCTAssertEqual(text(field), "")
    }

    /// Ticks and words on a multiple-choice question go as one answer, and words passed over
    /// for a pick come back to the composer after the card.
    func testWordsAndPicksAreSentTogether() throws {
        try mac("reset")
        addTeardownBlock { try? self.mac("reset") }
        try mac("ask", #"{"id": "s_palette"}"#)
        let app = try launch(["-session", "s_palette"])
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(on(app, "Photos · 1 of 3"))
        type("Hero only, maybe", into: field, app)
        option("All of them", app).tap()
        XCTAssertTrue(on(app, "Code · 2 of 3"))
        XCTAssertEqual(text(field), "", "the words stay with question 1")
        option("Diffs", app).tap()
        add("and the gutter", to: field)
        option("Code blocks", app).tap()
        XCTAssertEqual(text(field), "and the gutter", "ticking keeps the words")
        keep(app)
        app.buttons["question-next"].tap()
        XCTAssertTrue(on(app, "Switch · 3 of 3"))
        app.buttons["Back"].tap()
        XCTAssertEqual(text(field), "Code blocks, Diffs, and the gutter", "the whole answer, ready to edit")
        keep(app)
        app.buttons["question-next"].tap()
        XCTAssertTrue(on(app, "Switch · 3 of 3"))
        option("At sunset", app).tap()
        XCTAssertTrue(option("At sunset", app).waitForNonExistence(timeout: 10))
        XCTAssertEqual(try answers(), [Posted(id: "ask_3", answers: [
            .init(question: Posted.photos, labels: ["All of them"]),
            .init(question: Posted.code, labels: [], text: "Code blocks, Diffs, and the gutter"),
            .init(question: Posted.when, labels: ["At sunset"]),
        ])])
        XCTAssertTrue(wait(for: field, toRead: "Hero only, maybe"), "words not sent are given back")
        keep(app)
    }

    /// No connection for the last answer: the card stays, with the words.
    func testATypedAnswerThatCannotBeSentIsKept() throws {
        try mac("reset")
        addTeardownBlock { try? self.mac("reset") }
        try mac("ask", #"{"id": "s_palette"}"#)
        let app = try launch(["-session", "s_palette"])
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(on(app, "Photos · 1 of 3"))
        option("All of them", app).tap()
        XCTAssertTrue(on(app, "Code · 2 of 3"))
        option("Diffs", app).tap()
        app.buttons["question-next"].tap()
        XCTAssertTrue(on(app, "Switch · 3 of 3"))
        type("After dinner", into: field, app)
        try mac("down", #"{"seconds": 4}"#)
        app.buttons["composer-send"].tap()
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'After dinner'"), object: field)],
                                       timeout: 15) == .completed, "the words are back in the composer")
        keep(app)
        XCTAssertTrue(app.alerts.buttons["OK"].waitForExistence(timeout: 5), "the reason is said")
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(option("At sunset", app).isHittable, "the card stays")
        sleep(5)
        app.buttons["composer-send"].tap()
        XCTAssertTrue(option("At sunset", app).waitForNonExistence(timeout: 20))
        XCTAssertEqual(try answers(), [Posted(id: "ask_3", answers: [
            .init(question: Posted.photos, labels: ["All of them"]),
            .init(question: Posted.code, labels: ["Diffs"]),
            .init(question: Posted.when, labels: [], text: "After dinner"),
        ])])
    }

    /// The made-up agent's turn after a dismissed question ends a few seconds
    /// later and would put the session back to idle under the next question.
    private func settle(_ app: XCUIApplication) {
        sleep(5)
    }

    private func on(_ app: XCUIApplication, _ header: String) -> Bool {
        app.staticTexts[header].waitForExistence(timeout: 10)
    }

    private func option(_ label: String, _ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
    }

    private func text(_ field: XCUIElement) -> String {
        let value = field.value as? String ?? ""
        return value == field.placeholderValue ? "" : value
    }

    private func type(_ words: String, into field: XCUIElement, _ app: XCUIApplication) {
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        add(words, to: field)
    }

    private func clear(_ field: XCUIElement) {
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text(field).count))
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { self.text(field).isEmpty }
        }, object: nil)], timeout: 8) == .completed)
    }

    /// Types at the end of the field and waits for the app to have every key.
    private func add(_ words: String, to field: XCUIElement) {
        let before = text(field)
        field.typeText(words)
        XCTAssertTrue(wait(for: field, toRead: before + words), "typed: \(before + words)")
    }

    private func open(_ session: String, _ app: XCUIApplication) {
        app.buttons["show-sessions"].firstMatch.tap()
        let row = app.descendants(matching: .any)["session-row-" + session].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
    }

    /// What the app sent to the made-up Mac's /answer, oldest first.
    private func answers() throws -> [Posted] {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:)))
        let url = try XCTUnwrap(URL(string: "http://\(link.host ?? ""):\(link.port ?? 80)/fixture/answers"))
        return try JSONDecoder().decode([Posted].self, from: Data(contentsOf: url))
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

/// A body the app posted to /answer.
private struct Posted: Decodable, Equatable {
    struct Answer: Decodable, Equatable {
        var question: String
        var labels: [String]
        var text: String?
    }

    static let photos = "Which photos should dim in dark mode?", code = "Which code blocks get the dark theme?",
               when = "When should the reading view switch?"

    var id: String
    var answers: [Answer]?
    var dismiss: Bool?
}
