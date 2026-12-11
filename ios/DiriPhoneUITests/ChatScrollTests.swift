import os
import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: how a long chat (180 turns
/// each way, with code, tables and steps) scrolls and takes a streaming
/// reply. The app runs with `-perfLog YES`; `scripts/chat-perf.py` reads the
/// timings it logs between this test's marks.
@MainActor
final class ChatScrollTests: XCTestCase {
    private let marks = Logger(subsystem: "dev.dirijor.perf", category: "test")

    private func mark(_ name: String) { marks.notice("mark \(name, privacy: .public)") }

    private var link: URLComponents? {
        ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:))
    }

    private func mac(_ what: String, _ body: String = "{}") throws {
        let link = try XCTUnwrap(link)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(link.host ?? ""):\(link.port ?? 80)/fixture/\(what)")))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        let done = expectation(description: what)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 10)
    }

    private func open(_ session: String) throws -> (XCUIApplication, XCUIElement) {
        guard let address = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else { throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.") }
        try mac("long")
        let app = XCUIApplication()
        app.launchArguments = ["-endpoint", address, "-sidebar.closedProjects", "()", "-forgetNotes", "-perfLog", "YES", "-session", session]
        app.launch()
        let chat = app.scrollViews["chat"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 15))
        let newest = app.textViews.matching(NSPredicate(format: "value CONTAINS 'Turn 180:'")).firstMatch
        XCTAssertTrue(newest.waitForExistence(timeout: 15), "the newest turn is on screen")
        sleep(2)
        return (app, chat)
    }

    func testFlingingALongChat() throws {
        let (app, chat) = try open("s_long")
        mark("fling-start")
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTOSSignpostMetric.scrollDraggingMetric], options: options) {
            for _ in 0 ..< 3 { chat.swipeDown(velocity: .fast) }
            for _ in 0 ..< 3 { chat.swipeUp(velocity: .fast) }
        }
        mark("fling-end")
        XCTAssertTrue(app.state == .runningForeground)
    }

    func testStreamingIntoALongChat() throws {
        let (app, _) = try open("s_long")
        mark("stream-start")
        try mac("stream", #"{"sid":"s_long","repeat":3,"pause":0.05,"chunk":3}"#)
        // 270 words, three at a time every 50 ms, then a moment to settle.
        sleep(10)
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value CONTAINS 'on the sample library.'")).firstMatch.exists, "the reply arrived")
        mark("stream-end")
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.lifetime = .keepAlways
        add(picture)
    }

    func testScrollingUpLoadsEarlierTurns() throws {
        let (app, chat) = try open("s_long_paged")
        mark("earlier-start")
        let first = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'Turn 1:'")).firstMatch
        // Nine pages of forty: each fling lands near the top, and each page
        // that arrives above keeps the place.
        let middle = chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        for _ in 0 ..< 150 where !first.exists {
            middle.press(forDuration: 0.01, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 400)), withVelocity: XCUIGestureVelocity(6000), thenHoldForDuration: 0)
        }
        mark("earlier-end")
        XCTAssertTrue(first.exists, "every page arrived")
    }

    func testOpeningStepsMovesTheRestDown() throws {
        let (app, _) = try open("s_long")
        let steps = app.buttons.matching(identifier: "turn-steps").allElementsBoundByIndex.last { $0.isHittable }
        let button = try XCTUnwrap(steps)
        let label = button.label
        let reply = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'I looked at error reporting'")).firstMatch
        XCTAssertTrue(reply.exists)
        let before = reply.frame.minY
        button.tap()
        sleep(1)
        XCTAssertGreaterThan(reply.frame.minY, before + 100, "the reply moved down under the open steps")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier == 'turn-steps' AND label == %@", label)).firstMatch.value as? String, "Open")
        app.buttons.matching(NSPredicate(format: "identifier == 'turn-steps' AND label == %@", label)).firstMatch.tap()
        sleep(1)
        XCTAssertEqual(reply.frame.minY, before, accuracy: 1, "and back when they close")
    }
}
