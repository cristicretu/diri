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
        app.launchArguments = ["-endpoint", link] + arguments
        app.launch()
        return app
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
        app.buttons["tidepool"].firstMatch.tap()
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
}
