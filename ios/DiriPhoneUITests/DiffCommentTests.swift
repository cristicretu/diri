import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: comments on a session's
/// changes. Uses the same variables as `ScreenshotTests`.
@MainActor
final class DiffCommentTests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(_ session: String = "s_receipts", lacks: String = "[]", keeping: Bool = false) throws {
        continueAfterFailure = false
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        if !keeping {
            try mac("reset")
            try mac("lacks", #"{"features": \#(lacks)}"#)
            if session == "s_term" { try mac("agent-terminal") }
        }
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-session", session, "-changes.commented", "0"] + (keeping ? [] : ["-chat.unsent", "0"])
        app.launch()
        XCTAssertTrue(app.buttons["open-changes"].firstMatch.waitForExistence(timeout: 15))
        sleep(1)
    }

    @discardableResult
    private func mac(_ what: String, _ body: String? = "{}") throws -> Data {
        let at = try XCTUnwrap(ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:)))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(at.host ?? ""):\(at.port ?? 80)/fixture/\(what)")))
        if let body { (request.httpMethod, request.httpBody) = ("POST", Data(body.utf8)) }
        nonisolated(unsafe) var reply = Data()
        let done = expectation(description: what)
        URLSession.shared.dataTask(with: request) { data, _, _ in reply = data ?? Data(); done.fulfill() }.resume()
        wait(for: [done], timeout: 40)
        return reply
    }

    private func lastSent() throws -> [String: Any] {
        let all = try JSONSerialization.jsonObject(with: mac("sent", nil)) as? [[String: Any]]
        return try XCTUnwrap(all?.last)
    }

    private func line(_ number: String) -> XCUIElement { app.buttons["diff-line-\(number)"].firstMatch }
    private var field: XCUIElement { app.descendants(matching: .any)["comment-field"].firstMatch }
    private var place: XCUIElement { app.staticTexts["comment-place"].firstMatch }
    private var waiting: XCUIElementQuery { app.descendants(matching: .any).matching(identifier: "comment") }

    private func openChanges() {
        app.buttons["open-changes"].firstMatch.tap()
        XCTAssertTrue(line("15").waitForExistence(timeout: 10))
    }

    private func write(_ words: String) {
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        field.typeText(words)
    }

    private func save(_ name: String) {
        Thread.sleep(forTimeInterval: 0.6)
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    func testCommentsAcrossFilesGoWithTheMessage() throws {
        try launch()
        openChanges()
        XCTAssertTrue(app.staticTexts["Tap a line to comment on it"].exists)
        save("comments-1-hint")
        line("15").tap()
        XCTAssertTrue(place.waitForExistence(timeout: 3))
        XCTAssertEqual(place.label, "send.ts, line 15")
        line("17").tap()
        XCTAssertEqual(place.label, "send.ts, lines 15–17")
        app.buttons["One line down"].tap()
        XCTAssertEqual(place.label, "send.ts, lines 15–18")
        save("comments-2-range")
        write("Name the timeout.")
        save("comments-3-writing")
        XCTAssertTrue(line("18").isHittable, "the lines stay above the keyboard")
        app.buttons["comment-save"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 3))
        line("old-15").tap()
        XCTAssertEqual(place.label, "send.ts, removed line 15")
        write("Why was this here?")
        app.buttons["comment-save"].tap()
        for _ in 0 ..< 8 where !line("88").exists || !line("88").isHittable { app.swipeUp(velocity: .slow) }
        line("88").tap()
        write("Say how long.")
        app.buttons["comment-save"].tap()
        XCTAssertEqual(app.staticTexts["comment-count"].label, "3 comments")
        save("comments-4-inline")

        app.buttons["comments-write"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "in the message box")
        XCTAssertEqual(waiting.count, 3)
        save("comments-5-composer")
        app.textViews["composer-field"].firstMatch.typeText("Two things.")
        app.buttons["composer-send"].firstMatch.tap()
        sleep(2)
        XCTAssertEqual(waiting.count, 0)
        XCTAssertEqual(try lastSent()["text"] as? String, """
        Two things.

        Review comments on the diff (Uncommitted, vs HEAD):

        src/receipts/send.ts:15-18
        > +  try {
        > +    return await mail.send(receipt, {
        > +      idempotencyKey: `receipt-${order.id}`,
        > +      timeout: 10_000,
        Name the timeout.

        src/receipts/send.ts:15 (old)
        > -  for (let attempt = 0; attempt < 3; attempt++) {
        Why was this here?

        README.md:88
        > +Receipts carry the order id as their key. A timeout is checked
        Say how long.
        """)
        save("comments-6-sent")
    }

    func testCommentsOutliveTheAppAndTheirLines() throws {
        try launch()
        openChanges()
        line("16").tap()
        write("Not saved, only typed")
        app.terminate()
        // Meanwhile the agent went on: the line moved down.
        try mac("patch", ##"{"path": "src/receipts/send.ts", "patch": "@@ -14 +14,4 @@\n   const receipt = renderReceipt(order)\n+  // Once.\n+  const key = `receipt-${order.id}`\n+    return await mail.send(receipt, {\n"}"##)
        try launch(keeping: true)
        XCTAssertEqual(waiting.count, 1, "it waits in the message box")
        save("comments-7-relaunched")
        waiting.firstMatch.tap()
        XCTAssertTrue(place.waitForExistence(timeout: 5))
        XCTAssertEqual(place.label, "send.ts, line 17")
        app.buttons["comment-cancel"].tap()
        app.buttons["Close"].firstMatch.tap()
        try mac("patch", #"{"path": "src/receipts/send.ts", "patch": ""}"#)
        app.buttons["open-changes"].firstMatch.tap()
        let lost = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'not in the changes now'")).firstMatch
        XCTAssertTrue(lost.waitForExistence(timeout: 5) || waiting.firstMatch.exists)
        save("comments-8-lost")
        app.buttons["comment-remove"].firstMatch.tap()
        XCTAssertTrue(waiting.firstMatch.waitForNonExistence(timeout: 3))
        app.buttons["Close"].firstMatch.tap()
        XCTAssertEqual(waiting.count, 0)
    }

    func testCommentsForAnAgentInATerminal() throws {
        try launch("s_term")
        openChanges()
        line("15").tap()
        write("Why?")
        app.buttons["comment-save"].tap()
        app.buttons["comments-write"].tap()
        XCTAssertTrue(waiting.firstMatch.waitForExistence(timeout: 5))
        save("comments-9-terminal")
        app.buttons["composer-send"].firstMatch.tap()
        XCTAssertTrue(waiting.firstMatch.waitForNonExistence(timeout: 5))
        let sent = try lastSent()
        XCTAssertEqual(sent["paste"] as? Bool, true)
        XCTAssertTrue((sent["text"] as? String)?.hasPrefix("Review comments on the diff") == true)
    }

    func testAnOlderMacTakesNone() throws {
        try launch(lacks: #"["diffComments"]"#)
        app.buttons["open-changes"].firstMatch.tap()
        sleep(3)
        XCTAssertFalse(line("15").exists)
        XCTAssertFalse(app.staticTexts["Tap a line to comment on it"].exists)
        save("comments-older-mac")
    }
}
