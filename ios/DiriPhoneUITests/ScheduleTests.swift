import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: the Scheduled page and New
/// project. Uses the same variables as `ScreenshotTests`.
@MainActor
final class ScheduleUITests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(_ arguments: [String] = [], schedules: String = "some", lacks: String = "[]") throws {
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else { throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.") }
        continueAfterFailure = false
        try mac("reset")
        try mac("schedules", #"{"case": "\#(schedules)"}"#)
        try mac("lacks", #"{"features": \#(lacks)}"#)
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-forgetNotes", "-newTask.draft", "", "-newTask.model", "claude-opus-5-5",
                               "-newTask.folder", "/Users/sam/code/storefront", "-newProject.last", ""] + arguments
        app.launch()
        XCTAssertTrue(any("new-session").waitForExistence(timeout: 10))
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

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func words(_ text: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func appears(_ element: XCUIElement, _ why: String = "", line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 8), why, line: line)
    }

    private func openSchedules() {
        any("sidebar-schedules").tap()
        appears(app.navigationBars["Scheduled"])
    }

    private func choose(_ menu: String, _ item: String) {
        app.buttons[menu].tap()
        appears(app.buttons[item].firstMatch)
        app.buttons[item].firstMatch.tap()
    }

    private func openNewProject() {
        any("new-session").tap()
        appears(app.buttons["new-project"].firstMatch)
        app.buttons["new-project"].firstMatch.tap()
        appears(app.buttons["New project…"])
        app.buttons["New project…"].tap()
        appears(app.navigationBars["New project"])
    }

    // MARK: - Scheduled

    func testListDetailAndOpeningARun() throws {
        try launch()
        openSchedules()
        appears(any("schedule-s-triage"))
        XCTAssertTrue(words("Failed today at 14:00").exists)
        XCTAssertFalse(any("schedule-zone").exists, "the same clock needs no words")
        save("scheduled")
        any("schedule-s-triage").tap()
        appears(app.buttons["schedule-run"])
        XCTAssertTrue(words("--add-dir ../design").exists, "what only the Mac edits is still shown")
        save("schedule")
        app.swipeUp()
        save("schedule-runs")
        app.buttons["run-r1"].tap()
        XCTAssertTrue(app.navigationBars["Scheduled"].waitForNonExistence(timeout: 8))
        appears(app.textViews["composer-field"].firstMatch, "its session is open")
    }

    func testNothingScheduled() throws {
        try launch(schedules: "none")
        openSchedules()
        appears(app.staticTexts["Nothing is scheduled."])
        save("scheduled-empty")
        app.buttons["New schedule"].firstMatch.tap()
        appears(app.navigationBars["New schedule"])
    }

    func testAMacInAnotherTimeZone() throws {
        try launch(schedules: "elsewhere")
        openSchedules()
        appears(any("schedule-zone"))
        XCTAssertTrue(any("schedule-zone").label.contains("Japan"))
        save("scheduled-zone")
        any("schedule-s-deps").tap()
        app.buttons["schedule-edit"].tap()
        appears(any("schedule-zone"))
        // 7:30 on the Mac, whatever this phone's zone is.
        XCTAssertTrue(app.datePickers["schedule-time"].buttons.firstMatch.label.contains("7:30") || (app.datePickers["schedule-time"].buttons.firstMatch.value as? String)?.contains("7:30") == true)
        save("schedule-edit-zone")
    }

    func testRunNowOnceThoughTheAnswerIsLost() throws {
        try launch()
        openSchedules()
        any("schedule-s-flaky").tap()
        appears(app.buttons["schedule-run"])
        try mac("lose", #"{"times": 1}"#)
        app.buttons["schedule-run"].tap()
        let new = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'run-r-'"))
        appears(new.firstMatch)
        XCTAssertEqual(new.count, 1)
        XCTAssertFalse(app.buttons["schedule-run"].isEnabled)
        save("schedule-working")
    }

    func testPausingAndDiri1sQuestion() throws {
        try launch()
        openSchedules()
        app.switches["schedule-switch-s-old"].tap()
        appears(app.alerts.buttons["Turn on in both"])
        save("schedule-diri1")
        app.alerts.buttons["Cancel"].tap()
        XCTAssertEqual(app.switches["schedule-switch-s-old"].value as? String, "0")
        app.switches["schedule-switch-s-triage"].tap()
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '0'"), object: app.switches["schedule-switch-s-triage"])], timeout: 5) == .completed)
    }

    func testMakingOne() throws {
        try launch()
        openSchedules()
        app.buttons["schedule-new"].tap()
        let prompt = any("schedule-prompt")
        appears(prompt)
        XCTAssertFalse(app.buttons["schedule-save"].isEnabled)
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        prompt.typeText("Check the links on the site")
        save("schedule-new")
        choose("schedule-repeat", "Chosen days")
        appears(app.buttons["schedule-day-3"])
        save("schedule-new-days")
        choose("schedule-repeat", "Every few minutes or hours")
        appears(any("schedule-every"))
        save("schedule-new-interval")
        any("schedule-every").tap()
        any("schedule-every").typeText("0")
        app.buttons["schedule-save"].tap() // 20 hours, without leaving the field first
        appears(words("Every 20 hours"))
        app.buttons["schedule-new"].tap()
        appears(prompt)
        prompt.typeText("Check the links on the site")
        choose("schedule-repeat", "Once")
        appears(any("schedule-date"))
        save("schedule-new-once")
        choose("schedule-repeat", "Weekdays")
        app.buttons["schedule-save"].tap()
        appears(words("Check the links on the site"))
        XCTAssertTrue(app.navigationBars["New schedule"].waitForNonExistence(timeout: 5))
    }

    func testEditingKeepsWhatItDoesNotShowAndAsksBeforeDiscarding() throws {
        try launch()
        openSchedules()
        any("schedule-s-office").tap()
        appears(app.buttons["schedule-edit"])
        app.buttons["schedule-edit"].tap()
        appears(app.buttons["schedule-repeat"])
        XCTAssertTrue(app.buttons["schedule-repeat"].label.contains("every hour from 9:00 to 17:00"), "a rule only the Mac can make")
        XCTAssertFalse(app.buttons["schedule-save"].isEnabled, "nothing changed yet")
        let name = app.textFields["schedule-name"]
        name.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        name.typeText("s")
        app.buttons["Cancel"].tap()
        appears(app.alerts["Discard your changes?"])
        save("schedule-discard")
        app.alerts.buttons["Keep editing"].tap()
        app.buttons["schedule-save"].tap()
        XCTAssertTrue(app.navigationBars["Edit schedule"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(words("Weekdays, every hour from 9:00 to 17:00").exists)
    }

    func testDeletingAsksFirst() throws {
        try launch()
        openSchedules()
        any("schedule-s-office").tap()
        let delete = app.buttons["schedule-delete"]
        appears(delete)
        while !delete.isHittable { app.swipeUp() }
        delete.tap()
        appears(app.alerts["Delete this schedule?"])
        save("schedule-delete")
        app.alerts.buttons["Cancel"].tap()
        delete.tap()
        app.alerts.buttons["Delete"].tap()
        XCTAssertTrue(delete.waitForNonExistence(timeout: 5))
        appears(any("schedule-s-triage"))
        XCTAssertFalse(any("schedule-s-office").exists)
    }

    func testAnOlderMacHasNeither() throws {
        try launch(lacks: #"["schedules", "newProject"]"#)
        XCTAssertFalse(any("sidebar-schedules").exists)
        any("new-session").tap()
        appears(app.buttons["new-project"].firstMatch)
        app.buttons["new-project"].firstMatch.tap()
        appears(app.buttons["Open folder…"])
        XCTAssertFalse(app.buttons["New project…"].exists)
    }

    // MARK: - New project

    func testAnEmptyProject() throws {
        try launch()
        openNewProject()
        XCTAssertFalse(app.buttons["project-make"].isEnabled)
        let name = app.textFields["project-name"]
        name.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        name.typeText("storefront")
        app.buttons["project-make"].tap()
        appears(any("project-problem"), "one is there already")
        save("project-empty-taken")
        name.tap()
        name.typeText("2")
        app.buttons["project-make"].tap()
        XCTAssertTrue(app.navigationBars["New project"].waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["new-project"].firstMatch.label.contains("storefront2"), "ready to start there")
    }

    func testCloningGoesOnWithoutThePage() throws {
        try launch()
        try mac("clone", #"{"seconds": 9}"#)
        openNewProject()
        app.buttons["Clone"].firstMatch.tap()
        let address = app.textFields["project-address"]
        address.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        address.typeText("acme/api")
        save("project-clone")
        app.buttons["project-make"].tap()
        appears(any("project-progress"))
        sleep(3)
        save("project-progress")
        app.buttons["Close"].tap()
        openNewProject()
        appears(any("project-progress"), "still going")
        XCTAssertTrue(app.navigationBars["New project"].waitForNonExistence(timeout: 15))
        XCTAssertTrue(app.buttons["new-project"].firstMatch.label.contains("api"))
    }

    func testACloneThatFailsOrIsCancelled() throws {
        try launch()
        try mac("clone", #"{"seconds": 2, "fail": "That repository isn’t there, or your Mac can’t see it."}"#)
        openNewProject()
        app.buttons["Clone"].firstMatch.tap()
        let address = app.textFields["project-address"]
        address.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        address.typeText("acme/api")
        app.buttons["project-make"].tap()
        appears(any("project-problem"))
        save("project-failed")
        XCTAssertEqual(address.value as? String, "acme/api", "ready to try again")
        try mac("clone", #"{"seconds": 30}"#)
        app.buttons["project-make"].tap()
        appears(app.buttons["project-cancel"])
        app.buttons["project-cancel"].tap()
        appears(app.buttons["project-make"])
        XCTAssertFalse(any("project-problem").exists)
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
