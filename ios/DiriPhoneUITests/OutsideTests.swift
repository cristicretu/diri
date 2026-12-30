import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: links from the widgets, and
/// sharing from Safari and Photos.
///
/// Sharing needs the App Group and the shared keychain group, so a build with
/// an ad-hoc signature, and says so with `DIRI_SIGNED_APP`:
///
///     scripts/fixture-gateway.py --port 7391 &
///     TEST_RUNNER_DIRI_SHOTS_URL='http://127.0.0.1:7391/?token=fixture' \
///     TEST_RUNNER_DIRI_SIGNED_APP=1 \
///     xcodebuild test -only-testing:DiriPhoneUITests/OutsideTests \
///       CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- …
@MainActor
final class OutsideTests: XCTestCase {
    private var link: String!
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        self.link = link
        _ = try mac("fixture/reset", post: "{}")
    }

    /// Plays the Mac's part, or reads what it has.
    private func mac(_ path: String, post: String? = nil) throws -> Any? {
        let parts = try XCTUnwrap(URLComponents(string: link))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(parts.host ?? ""):\(parts.port ?? 80)/\(path)")))
        request.httpMethod = post == nil ? "GET" : "POST"
        request.httpBody = post.map { Data($0.utf8) }
        request.setValue("fixture", forHTTPHeaderField: "X-Diri-Token")
        let done = expectation(description: path)
        nonisolated(unsafe) var answer = Data()
        URLSession.shared.dataTask(with: request) { data, _, _ in
            answer = data ?? Data()
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        return try? JSONSerialization.jsonObject(with: answer)
    }

    /// What people sent to a chat, oldest first.
    private func sent(_ session: String) throws -> [String] {
        let page = try mac("api/session/\(session)/messages?limit=40") as? [String: Any]
        return ((page?["messages"] as? [[String: Any]]) ?? []).filter { $0["role"] as? String == "user" }.compactMap { $0["text"] as? String }
    }

    private func save(_ name: String, of shown: XCUIApplication? = nil) {
        let shot = (shown ?? app).screenshot(), attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    // MARK: - Links

    private func open(_ url: String) throws {
        app.open(try XCTUnwrap(URL(string: url)))
        let ask = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if ask.waitForExistence(timeout: 2) { ask.tap() }
    }

    func testAWidgetsLinksOpenTheChatAndTheUsagePage() throws {
        app.launchArguments = ["-endpoint", link, "-chat.unsent", "0"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["session-row-s_search"].firstMatch.waitForExistence(timeout: 15))
        try open("diri://session/s_search")
        XCTAssertTrue(app.textViews["composer-field"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Fix the gap too."].firstMatch.waitForExistence(timeout: 10) || app.textViews.count > 1)
        try open("diri://usage")
        XCTAssertTrue(app.descendants(matching: .any)["usage-sheet"].firstMatch.waitForExistence(timeout: 10))
        // Over the usage page, a session's link still shows the session.
        try open("diri://session/s_receipts")
        XCTAssertTrue(app.descendants(matching: .any)["usage-sheet"].firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.textViews["composer-field"].firstMatch.isHittable)
    }

    // MARK: - Sharing

    /// Pairs for real: a launch with `-endpoint` hands nothing to the share sheet.
    private func pair() throws {
        guard ProcessInfo.processInfo.environment["DIRI_SIGNED_APP"] != nil else { throw XCTSkip("Set TEST_RUNNER_DIRI_SIGNED_APP with a signed build.") }
        app.launchArguments = ["-clipboard", link, "-chat.unsent", "0"]
        app.launch()
        if app.buttons["pairing-paste"].waitForExistence(timeout: 6) { app.buttons["pairing-paste"].tap() }
        XCTAssertTrue(app.descendants(matching: .any)["session-row-s_receipts"].firstMatch.waitForExistence(timeout: 20))
        XCUIDevice.shared.press(.home) // the share sheet gets the list now
        sleep(2)
    }

    private func shareFromSafari() throws -> XCUIApplication {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        safari.open(try XCTUnwrap(URL(string: "https://example.com/")))
        let share = safari.buttons["ShareButton"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 20))
        share.tap()
        let diri = safari.cells["diri"].firstMatch
        XCTAssertTrue(diri.waitForExistence(timeout: 10), "diri is not in the share sheet")
        diri.tap()
        XCTAssertTrue(safari.descendants(matching: .any)["share-target"].firstMatch.waitForExistence(timeout: 15))
        return safari
    }

    private func choose(_ title: String, in shown: XCUIApplication) {
        shown.descendants(matching: .any)["share-target"].firstMatch.tap()
        let row = shown.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        save("share-targets", of: shown)
        row.tap()
    }

    func testALinkFromSafariArrivesOnce() throws {
        try pair()
        let before = try sent("s_receipts").count
        let safari = try shareFromSafari()
        choose("Customers get two receipts", in: safari)
        let line = safari.descendants(matching: .any)["share-line"].firstMatch
        line.tap()
        line.typeText("Is this ours?")
        save("share-link", of: safari)
        safari.buttons["share-send"].tap()
        XCTAssertTrue(safari.buttons["share-send"].waitForNonExistence(timeout: 15))
        app.activate()
        sleep(3)
        let after = try sent("s_receipts")
        XCTAssertEqual(after.count, before + 1)
        XCTAssertTrue(after.last?.hasPrefix("Is this ours?") == true && after.last?.contains("https://example.com/") == true, after.last ?? "")
    }

    func testAShareWhileTheMacIsAwayGoesWhenTheAppOpens() throws {
        try pair()
        let before = try sent("s_receipts").count
        let safari = try shareFromSafari()
        choose("Customers get two receipts", in: safari)
        _ = try mac("fixture/down", post: #"{"seconds": 25}"#)
        safari.buttons["share-send"].tap()
        XCTAssertTrue(safari.staticTexts["share-message"].waitForExistence(timeout: 20))
        save("share-kept", of: safari)
        safari.buttons["Done"].tap()
        sleep(20)
        app.activate()
        sleep(12)
        XCTAssertEqual(try sent("s_receipts").count, before + 1)
    }

    func testAPhotoLeftAsADraft() throws {
        try pair()
        let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        photos.launch()
        if photos.buttons["Continue"].waitForExistence(timeout: 4) { photos.buttons["Continue"].tap() }
        let photo = photos.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 15))
        photo.tap()
        photos.buttons["Share"].firstMatch.tap()
        let diri = photos.cells["diri"].firstMatch
        XCTAssertTrue(diri.waitForExistence(timeout: 10))
        diri.tap()
        XCTAssertTrue(photos.descendants(matching: .any)["share-target"].firstMatch.waitForExistence(timeout: 30))
        choose("Customers get two receipts", in: photos)
        save("share-photo", of: photos)
        photos.buttons["share-draft"].tap()
        app.activate()
        app.descendants(matching: .any)["session-row-s_receipts"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Remove picture"].firstMatch.waitForExistence(timeout: 15))
        save("share-photo-draft")
        XCTAssertEqual((try mac("fixture/uploads") as? [String])?.count, 1)
    }
}
