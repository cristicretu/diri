import XCTest

/// Opt-in: the agents' accounts and signing in, against `scripts/fixture-gateway.py`.
///
///     scripts/fixture-gateway.py --port 7392 &
///     TEST_RUNNER_DIRI_SHOTS_URL='http://127.0.0.1:7392/?token=fixture' \
///     TEST_RUNNER_DIRI_SHOTS_DIR=/tmp/shots \
///     xcodebuild … -only-testing:DiriPhoneUITests/AccountsTests test
///
/// `testSignsInForReal` runs against a scratch daemon with a stand-in `claude`;
/// `TerminalSignInTests` says how to start it. It also needs the `chat` it
/// prints, as TEST_RUNNER_DIRI_LOGIN_CHAT, and works once per start.
@MainActor
final class AccountsTests: XCTestCase {
    private var app: XCUIApplication!
    private let env = ProcessInfo.processInfo.environment

    override nonisolated func setUpWithError() throws { continueAfterFailure = false }

    override func tearDown() async throws { XCUIDevice.shared.appearance = .light }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func mac(_ what: String, _ body: String = "{}") async throws {
        let link = try XCTUnwrap(env["DIRI_SHOTS_URL"].flatMap { URL(string: $0) })
        var request = URLRequest(url: try XCTUnwrap(URL(string: "/fixture/\(what)", relativeTo: link)))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        _ = try await URLSession.shared.data(for: request)
    }

    private func open(_ session: String? = nil, _ more: [String] = []) async throws {
        guard let link = env["DIRI_SHOTS_URL"] else { throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.") }
        try await mac("reset")
        if session == "s_signin" { try await mac("signed-out") }
        launch(link, session, more)
    }

    private func launch(_ link: String, _ session: String?, _ more: [String] = []) {
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-forgetNotes", "-chat.unsent", ""] + (session.map { ["-session", $0] } ?? []) + more
        app.launch()
    }

    private func save(_ name: String) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let shot = XCUIScreen.main.screenshot()
        let picture = XCTAttachment(screenshot: shot)
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
        if let dir = env["DIRI_SHOTS_DIR"] {
            try? shot.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
    }

    private func gone(_ element: XCUIElement, _ seconds: TimeInterval) -> Bool {
        XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: element)], timeout: seconds) == .completed
    }

    private func showAccounts() {
        let settings = any("settings")
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let entry = app.buttons["Usage and accounts"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        XCTAssertTrue(any("account-claude").waitForExistence(timeout: 10))
        for _ in 0 ..< 5 where !any("accounts-add").isHittable { app.swipeUp() }
    }

    func testSwitchesRemovesAndAdds() async throws {
        try await open()
        showAccounts()
        save("accounts")
        XCTAssertFalse(any("account-use-claude").exists, "the account in use offers Use")
        any("account-use-a_work").tap()
        XCTAssertTrue(gone(any("account-use-a_work"), 5))
        XCTAssertTrue(any("account-use-claude").waitForExistence(timeout: 5))

        any("account-more-a_work").tap()
        app.buttons["Remove…"].firstMatch.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Claude Code goes on with sam@example.com. To use it again, you have to sign in."].exists)
        save("accounts-remove")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(any("account-a_work").exists, "Cancel removed it")
        any("account-more-a_work").tap()
        app.buttons["Remove…"].firstMatch.tap()
        alert.buttons["Remove"].tap()
        XCTAssertTrue(gone(any("account-a_work"), 5))

        any("accounts-add").tap()
        XCTAssertFalse(app.buttons["Grok Build"].exists, "an agent that isn't installed")
        app.buttons["Codex"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Sign in to Codex"].waitForExistence(timeout: 5))
        save("accounts-sign-in")
        XCTAssertTrue(gone(app.staticTexts["Sign in to Codex"], 15), "the sheet stayed after the login")
        XCTAssertTrue(app.staticTexts["new@example.com"].waitForExistence(timeout: 5))
        save("accounts-added")
    }

    func testCancelAddsNothing() async throws {
        try await open()
        showAccounts()
        any("accounts-add").tap()
        app.buttons["Codex"].firstMatch.tap()
        XCTAssertTrue(any("sign-in-cancel").waitForExistence(timeout: 5))
        any("sign-in-cancel").tap()
        XCTAssertTrue(gone(any("sign-in-cancel"), 5))
        XCTAssertFalse(app.staticTexts["new@example.com"].waitForExistence(timeout: 5))
    }

    func testAnOlderMacShowsUsageOnly() async throws {
        guard env["DIRI_SHOTS_URL"] != nil else { throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.") }
        try await mac("reset")
        try await mac("lacks", #"{"features": ["accounts"]}"#)
        try await mac("signed-out")
        launch(env["DIRI_SHOTS_URL"]!, nil)
        let settings = any("settings")
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        XCTAssertTrue(app.buttons["Usage"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Usage"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Usage"].waitForExistence(timeout: 5))
        XCTAssertFalse(any("accounts-add").waitForExistence(timeout: 3))
        app.terminate()
        launch(env["DIRI_SHOTS_URL"]!, "s_signin")
        XCTAssertTrue(any("composer-field").waitForExistence(timeout: 15))
        XCTAssertFalse(any("sign-in-card").waitForExistence(timeout: 3))
    }

    func testSignsInFromTheChatAndTriesAgain() async throws {
        try await open("s_signin")
        let signIn = any("sign-in")
        XCTAssertTrue(signIn.waitForExistence(timeout: 15))
        save("chat-signed-out")
        signIn.tap()
        XCTAssertTrue(app.staticTexts["Sign in to Claude"].waitForExistence(timeout: 5))
        XCTAssertTrue(gone(any("sign-in-cancel"), 15), "the sheet stayed after the login")
        XCTAssertTrue(app.staticTexts["Signed in to Claude"].waitForExistence(timeout: 5))
        save("chat-signed-in")
        any("sign-in-retry").tap()
        XCTAssertTrue(gone(any("sign-in-card"), 10))
    }

    func testLooks() async throws {
        XCUIDevice.shared.appearance = .dark
        try await open("s_signin")
        XCTAssertTrue(any("sign-in").waitForExistence(timeout: 15))
        save("chat-signed-out-dark")
        app.terminate()
        try await open()
        showAccounts()
        save("accounts-dark")
        app.terminate()

        XCUIDevice.shared.appearance = .light
        let large = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        try await open("s_signin", large)
        XCTAssertTrue(any("sign-in").waitForExistence(timeout: 15))
        XCTAssertTrue(any("sign-in").isHittable && any("sign-in-retry").isHittable)
        save("chat-signed-out-large")
        app.terminate()
        try await open(nil, large)
        showAccounts()
        save("accounts-large")
    }

    /// The login's page opens here, its answer goes back to the Mac.
    func testSignsInForReal() throws {
        guard let link = env["DIRI_LOGIN_URL"], let chat = env["DIRI_LOGIN_CHAT"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_LOGIN_URL and TEST_RUNNER_DIRI_LOGIN_CHAT.")
        }
        launch(link, chat)
        XCTAssertTrue(any("sign-in").waitForExistence(timeout: 20))
        any("sign-in").tap()
        let allowed = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Continue"]
        XCTAssertTrue(allowed.waitForExistence(timeout: 20), "the page never came to the phone")
        allowed.tap()
        let allow = app.webViews.links["Allow"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 20), "the site did not load")
        save("sign-in-page")
        allow.tap()
        XCTAssertTrue(app.staticTexts["Signed in to Claude"].waitForExistence(timeout: 20))
        any("sign-in-retry").tap()
        XCTAssertTrue(gone(any("sign-in-card"), 20))
    }
}
