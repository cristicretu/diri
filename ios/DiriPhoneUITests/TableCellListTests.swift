import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: a reply whose table cells
/// hold lists and line breaks written as inline HTML shows them as lines,
/// with no tags, finished and while it streams in.
///
///     scripts/fixture-gateway.py --port 7392 &
///     TEST_RUNNER_DIRI_SHOTS_URL='http://127.0.0.1:7392/?token=fixture' \
///     xcodebuild … -only-testing:DiriPhoneUITests/TableCellListTests test
///
/// With TEST_RUNNER_DIRI_SHOTS_DIR set it also saves `table-lists.png`.
@MainActor
final class TableCellListTests: XCTestCase {
    private func mac(_ link: URLComponents, _ what: String, _ body: String = "{}") throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(link.host ?? ""):\(link.port ?? 80)/fixture/\(what)")))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        let done = expectation(description: what)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 10)
    }

    private func tags(_ app: XCUIApplication) -> XCUIElementQuery {
        app.textViews.matching(NSPredicate(format: "value CONTAINS '<li' OR value CONTAINS '<ul' OR value CONTAINS '<ol' OR value CONTAINS '<br' OR value CONTAINS '</'"))
    }

    func testListsInTableCells() throws {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["DIRI_SHOTS_URL"], let link = URLComponents(string: address) else { throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.") }
        try mac(link, "reset")
        try mac(link, "tables")
        let app = XCUIApplication()
        app.launchArguments = ["-endpoint", address, "-sidebar.closedProjects", "()", "-forgetNotes", "-session", "s_tables"]
        app.launch()

        let owner = app.textViews.matching(NSPredicate(format: "value == %@", "Payments team\nBackup: Platform")).firstMatch
        XCTAssertTrue(owner.waitForExistence(timeout: 15), "a line break in a cell breaks the line")
        let item = app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", "A change fires no records/update event, so the nightly sweep stays.\nOne change")).firstMatch
        XCTAssertTrue(item.exists, "a list's items are lines of their own, without markers")
        let nested = app.textViews.matching(NSPredicate(format: "value == %@", "Wait 30 seconds.\nCheck the outbox\nsent: stop\nmissing: send again")).firstMatch
        XCTAssertTrue(nested.exists, "a nested list keeps its items")
        XCTAssertEqual(tags(app).count, 0, "no tags on screen")

        // A wide table with a list cell scrolls sideways to its last column.
        let events = app.textViews.matching(NSPredicate(format: "value == %@", "charge.refunded\ninvoice.paid")).firstMatch
        let onCall = app.textViews.matching(NSPredicate(format: "value == %@", "Platform\non call: Lee")).firstMatch
        events.swipeUp()
        XCTAssertTrue(events.isHittable, "the wide table's list cell is on screen")
        // Two lines of about 22 points: the column fits each item, so neither wraps to a third.
        XCTAssertTrue((40 ..< 60).contains(events.frame.height), "a two-item cell is two lines tall, not \(events.frame.height)")
        XCTAssertFalse(onCall.isHittable, "the last column starts off screen")
        events.swipeLeft()
        sleep(1)
        XCTAssertTrue(onCall.isHittable, "and scrolls into view")
        if let dir = env["DIRI_SHOTS_DIR"] {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("table-wide.png"))
        }
        if let dir = env["DIRI_SHOTS_DIR"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("table-lists.png"))
        }

        // The same reply again, two words at a time: no half tag shows on the way.
        try mac(link, "tables", #"{"stream": true}"#)
        for _ in 0 ..< 40 {
            XCTAssertEqual(tags(app).count, 0, "no tags while streaming")
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertTrue(app.state == .runningForeground)
    }
}
