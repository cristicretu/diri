import XCTest

/// Opt-in, against `diri-odin/scripts/phone_e2e.py BIN BIN --serve`, whose git, GitHub and `gh` are
/// all in its scratch folder. Its `scene.json` has what these need:
///
///     TEST_RUNNER_DIRI_SHIP_URL=<url> TEST_RUNNER_DIRI_SHIP_CHANGES=<ids.changes> \
///     TEST_RUNNER_DIRI_SHIP_PR=<ids.pr> xcodebuild … -only-testing:DiriPhoneUITests/ShipTests test
///
/// `TEST_RUNNER_DIRI_SHOTS_DIR` also saves each step as a PNG. The tests commit and merge for real
/// in that folder, so serve afresh for another run; `testScreens` changes nothing. It draws in the
/// simulator's appearance and, with `TEST_RUNNER_DIRI_SHIP_LARGE=1`, at the largest text.
@MainActor
final class ShipTests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(_ which: String, _ more: [String] = []) throws -> String {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        guard let link = env["DIRI_SHIP_URL"], let id = env[which] else { throw XCTSkip("Set TEST_RUNNER_DIRI_SHIP_URL and TEST_RUNNER_\(which).") }
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-sidebar.closedProjects", "()", "-session", id, "-chat.unsent", "0"] + more
        app.launch()
        XCTAssertTrue(app.buttons["Changes"].waitForExistence(timeout: 20))
        return id
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func tap(_ id: String, _ timeout: TimeInterval = 20) {
        let button = app.buttons[id].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: timeout), "no \(id)")
        button.tap()
    }

    private func write(_ words: String, in id: String) {
        let field = any(id)
        XCTAssertTrue(field.waitForExistence(timeout: 10), "no \(id)")
        field.tap()
        field.typeText(words)
    }

    /// A page scrolls to what is asked for; `isHittable` is false under the buttons at its foot.
    private func reach(_ element: XCUIElement) {
        for _ in 0 ..< 12 where !(element.exists && element.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(element.exists && element.isHittable, "never reached \(element)")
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

    /// From changed files to an open pull request, then its mark on the row.
    func testCommitPushAndOpen() throws {
        let id = try launch("DIRI_SHIP_CHANGES")
        tap("Changes")
        tap("ship-commit")
        XCTAssertFalse(app.buttons["commit"].isEnabled, "a commit needs a message")
        write("Retry a dropped connection", in: "commit-message")
        save("ship-commit-form")
        tap("commit-and-push")
        // Committed and pushed: what is left is the pull request, written from the commit.
        tap("ship-open", 60)
        XCTAssertFalse(app.buttons["ship-commit"].exists)
        let title = any("pr-title")
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.value as? String, "Retry a dropped connection")
        write("Three tries, then it gives up.", in: "pr-body")
        save("ship-open-form")
        tap("pr-open")
        tap("ship-pr", 60)
        XCTAssertTrue(app.staticTexts["feat/retry into main"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["pr-merge"].exists)
        save("ship-opened")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons["ship-pr"].waitForExistence(timeout: 10))
        app.buttons["Close"].firstMatch.tap()
        openSidebar()
        let row = any("session-row-" + id)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let marked = expectation(for: NSPredicate(format: "value BEGINSWITH 'PR #42'"), evaluatedWith: row)
        wait(for: [marked], timeout: 30)
        save("ship-row")
    }

    /// Read a review, answer it, hand it to the agent.
    func testReviewAndFixWithAgent() throws {
        _ = try launch("DIRI_SHIP_PR")
        openPullRequest()
        XCTAssertTrue(app.staticTexts["fix/timeout into main"].exists)
        let thread = any("thread-PRRT_1")
        let reply = thread.buttons["Reply"]
        reach(reply)
        reply.tap()
        write("Added one for uploads.", in: "words")
        save("ship-reply")
        tap("reply-send")
        let said = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Added one for uploads.'")).firstMatch
        XCTAssertTrue(said.waitForExistence(timeout: 30))
        let fix = thread.buttons["Fix with agent"]
        reach(fix)
        fix.tap()
        // In the message box, for the person to send.
        let field = app.textViews["composer-field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let written = expectation(for: NSPredicate(format: "value CONTAINS 'src/client.ts'"), evaluatedWith: field)
        wait(for: [written], timeout: 10)
        save("ship-fix-with-agent")
    }

    /// Merging asks first, and Cancel leaves it open.
    func testZMergeAsksFirst() throws {
        _ = try launch("DIRI_SHIP_PR")
        openPullRequest()
        let merge = app.buttons["pr-merge"]
        XCTAssertTrue(merge.waitForExistence(timeout: 10))
        merge.tap()
        let asked = app.alerts["Squash and merge #41 into main?"]
        XCTAssertTrue(asked.waitForExistence(timeout: 5))
        XCTAssertTrue(asked.staticTexts.matching(NSPredicate(format: "label CONTAINS '1 check is failing.'")).firstMatch.exists)
        save("ship-merge-asks")
        asked.buttons["Cancel"].tap()
        XCTAssertTrue(merge.isEnabled)
        merge.tap()
        XCTAssertTrue(asked.waitForExistence(timeout: 5))
        asked.buttons["Squash and merge"].tap()
        let merged = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Merged'")).firstMatch
        XCTAssertTrue(merged.waitForExistence(timeout: 60))
        XCTAssertFalse(merge.exists)
        save("ship-merged")
    }

    /// Every page as it is found, for looking at.
    func testScreens() throws {
        let large = ProcessInfo.processInfo.environment["DIRI_SHIP_LARGE"] == "1"
        let size = large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
        _ = try launch("DIRI_SHIP_CHANGES", size)
        tap("Changes")
        XCTAssertTrue(any("ship-bar").waitForExistence(timeout: 20))
        save("screen-changes")
        if app.buttons["ship-commit"].exists {
            tap("ship-commit")
            XCTAssertTrue(any("commit-message").waitForExistence(timeout: 10))
            save("screen-commit")
        }
        app.terminate()
        _ = try launch("DIRI_SHIP_PR", size)
        openPullRequest()
        save("screen-pr")
        reach(any("thread-PRRT_1").buttons["Reply"])
        save("screen-pr-thread")
        tap("pr-review")
        XCTAssertTrue(app.buttons["review-approve"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["review-changes"].isEnabled, "asking for changes needs words")
        save("screen-review")
        app.terminate()
        _ = try launch("DIRI_SHIP_PR", size)
        openSidebar()
        XCTAssertTrue(any("sidebar").waitForExistence(timeout: 10))
        save("screen-rows")
    }

    private func openPullRequest() {
        tap("Changes")
        tap("ship-pr")
        XCTAssertTrue(app.staticTexts["Give up after five seconds"].firstMatch.waitForExistence(timeout: 30))
    }

    private func openSidebar() {
        let button = app.buttons["Sessions"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
    }
}
