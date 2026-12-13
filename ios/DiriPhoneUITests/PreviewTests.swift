import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: a session's dev server, open
/// on the phone through the Mac. The fixture's tunnel serves a tiny shop.
/// `TEST_RUNNER_DIRI_SHOTS_DIR` also saves each step as a PNG.
@MainActor
final class PreviewTests: XCTestCase {
    private func launch(_ session: String) throws -> XCUIApplication {
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        try reset(link)
        let app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-session", session]
        app.launch()
        return app
    }

    private func reset(_ link: String) throws {
        let parts = try XCTUnwrap(URLComponents(string: link))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(parts.host ?? ""):\(parts.port ?? 80)/fixture/reset")))
        request.httpMethod = "POST"
        let done = expectation(description: "reset")
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 10)
    }

    func testOpenFollowAndReload() throws {
        let app = try launch("s_receipts")
        let open = app.buttons["open-preview"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.staticTexts["Spring collection, 24 items."].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["preview-address"].value as? String, "localhost:5173/")
        save(app, "preview-page")
        // An absolute http://localhost:5173 link: it still reaches the Mac.
        page.links["Recent orders"].tap()
        XCTAssertTrue(page.staticTexts["Loaded 1 time"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["preview-address"].value as? String, "localhost:5173/orders")
        save(app, "preview-orders")
        app.buttons["preview-reload"].tap()
        XCTAssertTrue(page.staticTexts["Loaded 2 times"].waitForExistence(timeout: 10))
        app.buttons["preview-back"].tap()
        XCTAssertTrue(page.links["Old link"].waitForExistence(timeout: 10))
        // A redirect to an absolute localhost address.
        page.links["Old link"].tap()
        XCTAssertTrue(page.staticTexts["Loaded 3 times"].waitForExistence(timeout: 10))
        app.buttons["preview-close"].tap()
        XCTAssertTrue(open.waitForExistence(timeout: 5))
    }

    func testSeveralServersAndAStoppedOne() throws {
        let app = try launch("s_shell")
        let open = app.buttons["open-preview"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        XCTAssertTrue(app.buttons["5173 · Storefront"].waitForExistence(timeout: 5))
        save(app, "preview-menu")
        app.buttons["6006 · Storybook"].tap()
        let notice = app.staticTexts["preview-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertEqual(notice.label, "The server on port 6006 stopped.")
        save(app, "preview-stopped")
        app.buttons["preview-address"].tap()
        app.buttons["5173 · Storefront"].tap()
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Spring collection, 24 items."].waitForExistence(timeout: 10))
        XCTAssertFalse(notice.exists && notice.isHittable)
    }

    func testHiddenWithoutServers() throws {
        let app = try launch("s_migrate")
        XCTAssertTrue(app.buttons["session-menu"].waitForExistence(timeout: 10))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertFalse(app.buttons["open-preview"].exists && app.buttons["open-preview"].isHittable)
    }

    private func save(_ app: XCUIApplication, _ name: String) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
        if let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }
}
