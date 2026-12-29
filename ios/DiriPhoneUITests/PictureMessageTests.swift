import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: messages that are only
/// pictures. Uses the same variables as `ScreenshotTests`.
@MainActor
final class PictureMessageTests: XCTestCase {
    private var app: XCUIApplication!

    private func launch() throws {
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        for step in ["reset", "pictures"] {
            let at = try XCTUnwrap(URLComponents(string: link))
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(at.host ?? ""):\(at.port ?? 80)/fixture/\(step)")))
            request.httpMethod = "POST"
            let done = expectation(description: step)
            URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
            wait(for: [done], timeout: 10)
        }
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-session", "s_pictures"]
        app.launch()
        XCTAssertTrue(app.textViews["composer-field"].firstMatch.waitForExistence(timeout: 10))
        sleep(2)
    }

    func testOnlyPicturesHaveNoBubble() throws {
        try launch()
        save("end")
        XCTAssertTrue(says("Make [Image 1] look like [Image 2]").exists, "words keep their bubble")
        XCTAssertTrue(says("[Image 1]").exists, "the queued one: its picture can't be shown")
        XCTAssertEqual(app.textViews.matching(NSPredicate(format: "value BEGINSWITH '[Image'")).count, 1, "only the queued one")
        XCTAssertTrue(app.buttons["Remove"].exists)
        XCTAssertTrue(pictures("Picture").exists)
        app.swipeDown()
        app.swipeDown()
        sleep(1)
        save("top")
        XCTAssertTrue(pictures("Picture").exists)
        XCTAssertTrue(pictures("3 pictures").exists)
        XCTAssertFalse(says("[Image 1]").isHittable)
    }

    private func says(_ words: String) -> XCUIElement {
        app.textViews.matching(NSPredicate(format: "value == %@", words)).firstMatch
    }

    private func pictures(_ label: String) -> XCUIElement {
        app.images.matching(NSPredicate(format: "identifier == 'message-pictures' AND label == %@", label)).firstMatch
    }

    /// Picks a picture on the phone and sends it with no words.
    func testSendingOnlyAPicture() throws {
        try launch()
        app.buttons["Add a picture"].firstMatch.tap()
        let photo = app.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 60), "a new simulator fills its library slowly")
        photo.tap()
        app.buttons["Add"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Remove picture"].waitForExistence(timeout: 10))
        sleep(2)
        let before = app.images.matching(identifier: "message-pictures").count
        app.buttons["composer-send"].firstMatch.tap()
        save("sent-at-once")
        sleep(3)
        save("sent")
        XCTAssertGreaterThan(app.images.matching(identifier: "message-pictures").count, before)
    }

    /// A copied picture pastes from the field's edit menu, and with ⌘V.
    func testPastingAPicture() throws {
        try launch()
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        }
        let field = app.textViews["composer-field"].firstMatch
        field.tap()
        sleep(1)
        field.press(forDuration: 1.2)
        let paste = app.menuItems["Paste"].firstMatch
        let offered = paste.waitForExistence(timeout: 5)
        save("paste-menu")
        XCTAssertTrue(offered)
        paste.tap()
        XCTAssertTrue(app.buttons["Remove picture"].waitForExistence(timeout: 10))
        sleep(1)
        save("pasted")
        // The simulator drops the first key after it starts, whatever it is.
        field.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: [])
        sleep(1)
        field.typeKey("v", modifierFlags: .command)
        let two = expectation(for: NSPredicate(format: "count == 2"), evaluatedWith: app.buttons.matching(NSPredicate(format: "label == 'Remove picture'")))
        wait(for: [two], timeout: 10)
        save("pasted-twice")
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
}
