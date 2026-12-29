import XCTest

/// Opt-in: signs a command-line tool in from the phone's terminal, against a
/// scratch daemon.
///
///     python3 diri-odin/scripts/phone_e2e.py BIN BIN --serve-login <this Mac's own address>
///     TEST_RUNNER_DIRI_LOGIN_URL=<url> TEST_RUNNER_DIRI_LOGIN_SESSION=<session> \
///     xcodebuild … -only-testing:DiriPhoneUITests/TerminalSignInTests test
///
/// Cleanup: end the script; it removes its daemon.
@MainActor
final class TerminalSignInTests: XCTestCase {
    private var app: XCUIApplication!
    private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }
    private var terminal: XCUIElement { app.descendants(matching: .any)["terminal-text"].firstMatch }

    override nonisolated func setUpWithError() throws { continueAfterFailure = false }

    private func open() throws {
        let env = ProcessInfo.processInfo.environment
        guard let link = env["DIRI_LOGIN_URL"], let session = env["DIRI_LOGIN_SESSION"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_LOGIN_URL and TEST_RUNNER_DIRI_LOGIN_SESSION.")
        }
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-session", session]
        app.launch()
        XCTAssertTrue(app.buttons["terminal-keyboard"].waitForExistence(timeout: 20))
        app.buttons["terminal-keyboard"].tap()
        let tip = app.buttons["Continue"] // the keyboard's first-run tip
        if tip.waitForExistence(timeout: 2) { tip.tap() }
        run("clear")
        XCTAssertTrue(wait(10) { !self.terminal.label.contains("Allow") })
    }

    private func run(_ command: String) { app.typeText(command + "\n") }

    private func wait(_ seconds: TimeInterval, _ met: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if met() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        return met()
    }

    private func save(_ name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
        if let folder = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
    }

    /// The tool opens its page with $BROWSER and waits on localhost.
    func testToolOpensItsPageHereAndGetsTheAnswer() throws {
        try open()
        run("signin")
        let allowed = springboard.buttons["Continue"]
        XCTAssertTrue(allowed.waitForExistence(timeout: 15), "the page never came to the phone")
        save("1-asks")
        allowed.tap()
        let allow = app.webViews.links["Allow"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 20), "the site did not load")
        save("2-site")
        allow.tap()
        XCTAssertTrue(wait(15) { self.terminal.exists && self.terminal.label.contains("signed in with c0de") }, "the tool got no answer")
        XCTAssertTrue(wait(6) { !self.app.webViews.firstMatch.exists }, "the page stayed open")
        save("3-done")
    }

    /// A tool that only prints its link: the button, the menu and the text page.
    func testPrintedLinkMenuCopyAndPaste() throws {
        try open()
        run("printf 'Login at:\\nhttps://www.npmjs.com/login?next=/login/cli/0a1b2c3d-1111-2222-3333-444455556666-0a1b2c3d-1111-2222-3333-444455556666-0a1b2c3d-1111-2222\\n'")
        let button = app.buttons["terminal-sign-in"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertEqual(button.label, "Sign in to npmjs.com")
        save("4-printed")
        run("clear; printf 'https://a.dev/hello\\n\\n'")
        XCTAssertTrue(wait(10) { !button.exists }, "the button outlived its link")
        // The first line, just under the title bar.
        XCTAssertTrue(wait(5) { self.terminal.label.hasPrefix("https://a.dev/hello") }, terminal.label)
        let row = Self.firstRow(terminal, app)
        row.press(forDuration: 0.9)
        XCTAssertTrue(item("Copy Link").waitForExistence(timeout: 3))
        save("5-menu")
        item("Copy Link").tap()
        row.press(forDuration: 0.9)
        item("Paste").tap()
        XCTAssertTrue(wait(10) { self.terminal.label.components(separatedBy: "https://a.dev/hello").count == 3 }, terminal.label)
        row.press(forDuration: 0.9)
        item("Select Text").tap()
        let text = app.textViews["terminal-select"]
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertTrue((text.value as? String ?? "").contains("https://a.dev/hello"))
        save("6-select")
        app.buttons["Done"].firstMatch.tap()
    }

    private func item(_ title: String) -> XCUIElement {
        let menu = app.menuItems[title].firstMatch
        return menu.waitForExistence(timeout: 3) ? menu : app.buttons[title].firstMatch
    }

    /// A little below the first line, as a finger lands.
    private static func firstRow(_ terminal: XCUIElement, _ app: XCUIApplication) -> XCUICoordinate {
        let frame = terminal.frame
        let bar = app.buttons["session-menu"].frame.maxY
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.minX + 40, dy: bar + 22))
    }
}
