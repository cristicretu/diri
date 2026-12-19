import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: wrapping a chat code block.
/// Uses the same variables as `ScreenshotTests`; with `DIRI_SHOTS_DIR` set it
/// also writes before and after pictures there.
@MainActor
final class CodeWrapTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private func mac(_ what: String, _ body: String = "{}") throws {
        let link = try XCTUnwrap(env["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:)))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(link.host ?? ""):\(link.port ?? 80)/fixture/\(what)")))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        let done = expectation(description: what)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 10)
    }

    private func open() throws -> XCUIApplication {
        guard let link = env["DIRI_SHOTS_URL"] else { throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.") }
        try mac("reset")
        try mac("code")
        let app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-sidebar.closedProjects", "()", "-forgetNotes", "-session", "s_code"]
        app.launch()
        XCTAssertTrue(app.scrollViews["chat"].firstMatch.waitForExistence(timeout: 15))
        return app
    }

    /// A code block as it is on screen now: where its text is, and its Wrap
    /// button if it shows one. Read at once, because the chat moves and its
    /// views are reused; a block is found again for each check.
    private struct Block {
        let text: CGRect, value: String
        let wrap: CGRect?, on: Bool
    }

    /// The block whose code starts so, the `index`th of them (the last by
    /// default), waiting a moment for the chat to settle.
    private func block(_ app: XCUIApplication, _ start: String, _ index: Int? = nil, wait: Double = 5) -> Block? {
        let end = Date().addingTimeInterval(wait)
        var found: Block?
        repeat {
            let texts = app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", start)).allElementsBoundByIndex
            if let text = index.map({ $0 < texts.count ? texts[$0] : nil }) ?? texts.last, text.exists {
                let frame = text.frame, value = text.value as? String ?? ""
                let button = app.descendants(matching: .any).matching(identifier: "code-wrap").allElementsBoundByIndex
                    .map { ($0.frame, $0.isSelected) }
                    .filter { $0.0.maxY < frame.minY && frame.minY - $0.0.maxY < 60 }
                    .min { frame.minY - $0.0.maxY < frame.minY - $1.0.maxY }
                found = Block(text: frame, value: value, wrap: button?.0, on: button?.1 ?? false)
                if found?.wrap != nil { return found }
            }
            usleep(250_000)
        } while Date() < end
        return found
    }

    private func tap(_ app: XCUIApplication, _ rect: CGRect?) throws {
        let rect = try XCTUnwrap(rect, "a Wrap button")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: rect.midX, dy: rect.midY)).tap()
    }

    private func save(_ app: XCUIApplication, _ name: String) {
        guard let dir = env["DIRI_SHOTS_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    func testLongLinesWrapUntilTurnedOff() throws {
        let app = try open()
        let draft = "Subject: Receipts are fixed"
        let before = try XCTUnwrap(block(app, draft))
        save(app, "wrapped")
        XCTAssertNotNil(before.wrap, "a long line shows Wrap")
        XCTAssertTrue(before.on, "wrapped from the start")
        XCTAssertTrue(before.value.hasPrefix("Subject: Receipts are fixed\n\nHi Sam,"), "the numbers are not part of the code")
        try tap(app, before.wrap)
        sleep(1)
        save(app, "unwrapped")
        let after = try XCTUnwrap(block(app, draft))
        XCTAssertFalse(after.on, "off")
        XCTAssertLessThan(after.text.height, before.text.height, "one row a line")
        XCTAssertGreaterThan(after.text.width, before.text.width, "running past the edge")
        XCTAssertEqual(after.value, before.value)
        // A block whose lines fit never offers it, and has no numbers.
        let fits = try XCTUnwrap(block(app, "pnpm install", wait: 1))
        XCTAssertEqual(fits.value, "pnpm install\npnpm test")
        XCTAssertNil(fits.wrap)
        XCTAssertEqual(fits.text.minX, after.text.minX, accuracy: 1, "no room kept for numbers")
        XCTAssertLessThan(after.text.minX, before.text.minX, "the wrapped block keeps room for its numbers")
        try tap(app, after.wrap)
        sleep(1)
        let on = try XCTUnwrap(block(app, draft))
        XCTAssertTrue(on.on, "on again")
        XCTAssertEqual(on.text.height, before.text.height, accuracy: 1, "back as it was")
    }

    func testALoneLineWrapsWithoutANumber() throws {
        let app = try open()
        let chat = app.scrollViews["chat"].firstMatch
        let change = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'await mail.send'")).firstMatch
        for _ in 0 ..< 6 where !(change.exists && change.isHittable) { chat.swipeDown() }
        let lone = try XCTUnwrap(block(app, "await mail.send"))
        XCTAssertTrue(lone.on)
        let draft = try XCTUnwrap(block(app, "Subject: Receipts are fixed", 0, wait: 0))
        XCTAssertLessThan(lone.text.minX, draft.text.minX, "no room kept for a number")
        XCTAssertGreaterThan(lone.text.height, 30, "wraps onto more rows")
    }

    func testTwoIdenticalBlocksWrapApart() throws {
        let app = try open()
        let chat = app.scrollViews["chat"].firstMatch
        let check = "pnpm test billing"
        let blocks = app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", check))
        for _ in 0 ..< 6 where !(blocks.count == 2 && blocks.element(boundBy: 0).isHittable && blocks.element(boundBy: 1).isHittable) { chat.swipeDown() }
        XCTAssertEqual(blocks.count, 2)
        let first = try XCTUnwrap(block(app, check, 0)), second = try XCTUnwrap(block(app, check, 1))
        XCTAssertTrue(first.on && second.on)
        try tap(app, first.wrap)
        sleep(1)
        let firstAfter = try XCTUnwrap(block(app, check, 0)), secondAfter = try XCTUnwrap(block(app, check, 1))
        XCTAssertFalse(firstAfter.on)
        XCTAssertEqual(try XCTUnwrap(firstAfter.wrap).minY, try XCTUnwrap(first.wrap).minY, accuracy: 1, "the block stays where it was")
        XCTAssertLessThan(firstAfter.text.height, first.text.height)
        XCTAssertTrue(secondAfter.on, "the same code elsewhere stays as it was")
        XCTAssertEqual(secondAfter.text.height, second.text.height, accuracy: 1)
    }

    func testABlockStreamsWrappedAndCanBeUnwrapped() throws {
        let app = try open()
        let source = "```text\n" + (0 ..< 40).map { "streamed\($0)" }.joined(separator: " ") + "\nshort line\n"
            + (0 ..< 60).map { "more\($0)" }.joined(separator: " ") + "\n```"
        let body = try JSONSerialization.data(withJSONObject: ["sid": "s_code", "text": source, "pause": 0.6, "chunk": 2])
        try mac("stream", String(decoding: body, as: UTF8.self))
        let streaming = try XCTUnwrap(block(app, "streamed0", wait: 40), "Wrap shows once a line runs past the edge")
        XCTAssertTrue(streaming.on, "it streams in wrapped")
        XCTAssertFalse(streaming.value.hasSuffix("more59"), "while it was still streaming")
        save(app, "streaming")
        let done = app.textViews.matching(NSPredicate(format: "value ENDSWITH 'more59'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 60), "the block finished")
        sleep(1)
        var finished = try XCTUnwrap(block(app, "streamed0"))
        XCTAssertTrue(finished.on, "still wrapped after it streamed")
        XCTAssertGreaterThan(finished.text.height, streaming.text.height)
        // Taller than the screen now: bring its header out from under the bar.
        let chat = app.scrollViews["chat"].firstMatch
        for _ in 0 ..< 4 where (finished.wrap?.minY ?? 0) < 150 {
            let middle = chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 200)))
            sleep(1)
            finished = try XCTUnwrap(block(app, "streamed0"))
        }
        try tap(app, finished.wrap)
        sleep(1)
        let after = try XCTUnwrap(block(app, "streamed0"))
        XCTAssertFalse(after.on, "unwrapped")
        XCTAssertLessThan(after.text.height, finished.text.height)
        XCTAssertEqual(after.value, String(source.dropFirst(8).dropLast(4)))
    }

    func testRotatingKeepsItWrapped() throws {
        let app = try open()
        defer { XCUIDevice.shared.orientation = .portrait }
        let draft = "Subject: Receipts are fixed"
        let tall = try XCTUnwrap(block(app, draft)).text.height
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        save(app, "landscape")
        let wide = try XCTUnwrap(block(app, draft, wait: 2))
        XCTAssertLessThanOrEqual(wide.text.height, tall, "a wider block needs no more rows")
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        let back = try XCTUnwrap(block(app, draft))
        XCTAssertTrue(back.on)
        XCTAssertEqual(back.text.height, tall, accuracy: 1, "and rewraps as before")
    }

    /// Pictures for review: the top of a reply as it opens (wrapped) and with
    /// both long blocks unwrapped, then a block of lines that are hard to wrap.
    func testCapture() throws {
        guard env["DIRI_SHOTS_DIR"] != nil else { throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_DIR.") }
        let app = try open()
        let chat = app.scrollViews["chat"].firstMatch
        let draft = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'Subject: Receipts are fixed'")).firstMatch
        for _ in 0 ..< 8 where !(draft.isHittable && draft.frame.minY > 200) { chat.swipeDown() }
        sleep(1)
        save(app, "wrapped-top")
        try tap(app, try XCTUnwrap(block(app, "Subject: Receipts are fixed", 0)).wrap)
        sleep(1)
        if let change = block(app, "await mail.send", wait: 1)?.wrap, change.maxY < app.frame.height * 0.6 {
            try tap(app, change)
            sleep(1)
        }
        save(app, "unwrapped-top")
        let hard = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'tab:'")).firstMatch
        for _ in 0 ..< 8 where !(hard.exists && hard.isHittable && hard.frame.minY < 400) { chat.swipeUp(velocity: .slow) }
        sleep(1)
        save(app, "wrapped-hard")
        try tap(app, try XCTUnwrap(block(app, "tab:")).wrap)
        sleep(1)
        save(app, "unwrapped-hard")
    }
}
