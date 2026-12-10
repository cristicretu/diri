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

    func testAllowFromHome() throws {
        let app = try launch()
        let allow = app.buttons["allow"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 10))
        allow.tap()
        XCTAssertTrue(allow.waitForNonExistence(timeout: 10), "the request stays answered")
        app.buttons["session-row-s_migrate"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Allowed"].waitForExistence(timeout: 10))
    }

    func testReplyArrives() throws {
        let app = try launch(["-session", "s_receipts"])
        let field = app.descendants(matching: .any)["composer-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        field.typeText("Send the correction email too")
        app.buttons["composer-send"].tap()
        XCTAssertTrue(app.staticTexts["Send the correction email too"].waitForExistence(timeout: 5))
        let reply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'everything passes'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == 'Send the correction email too'")).count, 1)
    }

    func testQuestionIsAnswered() throws {
        let app = try launch(["-session", "s_palette"])
        let option = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Only bright ones'")).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 10))
        option.tap()
        XCTAssertTrue(option.waitForNonExistence(timeout: 10))
    }
}
