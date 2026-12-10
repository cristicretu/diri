import XCTest

/// Opt-in: walks the app against `scripts/fixture-gateway.py` and writes a PNG
/// of each screen, for review and PR media.
///
///     scripts/fixture-gateway.py --port 7392 &
///     TEST_RUNNER_DIRI_SHOTS_URL='http://127.0.0.1:7392/?token=fixture' \
///     TEST_RUNNER_DIRI_SHOTS_DIR=/tmp/shots \
///     xcodebuild … -only-testing:DiriPhoneUITests/ScreenshotTests test
@MainActor
final class ScreenshotTests: XCTestCase {
    private var link = ""
    private var dir = ""

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let link = env["DIRI_SHOTS_URL"], let dir = env["DIRI_SHOTS_DIR"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL and TEST_RUNNER_DIRI_SHOTS_DIR.")
        }
        self.link = link
        self.dir = dir
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    func testCaptureScreens() {
        var app = launch()
        save("home")
        app.buttons["new-session"].firstMatch.tap()
        settle(1.5)
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); settle(1) }
        app.typeText("Show delivery dates on the order page")
        settle(0.5)
        save("new-task")
        app.terminate()

        for session in ["s_receipts", "s_migrate", "s_palette", "s_search"] {
            app = launch(session)
            save("chat-\(session.dropFirst(2))")
            if session == "s_receipts" {
                app.swipeUp()
                settle(1)
                save("chat-receipts-end")
                // An older Mac sends no counts, so there the menu is the way in.
                if app.buttons["open-changes"].firstMatch.exists {
                    app.buttons["open-changes"].firstMatch.tap()
                } else {
                    app.buttons["session-menu"].tap()
                    app.buttons["Changes"].firstMatch.tap()
                }
                settle(1.5)
                save("changes")
            }
            app.terminate()
        }
    }

    private func launch(_ session: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-endpoint", link] + (session.map { ["-session", $0] } ?? [])
        app.launch()
        settle(3)
        return app
    }

    private func save(_ name: String) {
        try? XCUIScreen.main.screenshot().pngRepresentation
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
