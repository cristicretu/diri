import XCTest

/// Opt-in, against `scripts/fixture-gateway.py` misbehaving on purpose: the
/// list and the project icons arrive although requests fail, streams drop
/// and the app goes away and comes back.
///
///     scripts/fixture-gateway.py --port 7391 --also-port 7392 &
///     TEST_RUNNER_DIRI_SHOTS_URL='http://127.0.0.1:7391/?token=fixture' \
///     TEST_RUNNER_DIRI_SECOND_URL='http://127.0.0.1:7392/?token=fixture' \
///     xcodebuild test -only-testing:DiriPhoneUITests/ReliabilityTests …
@MainActor
final class ReliabilityTests: XCTestCase {
    private var link: String!

    override func setUp() async throws {
        continueAfterFailure = false
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        self.link = link
        try mac("reset")
    }

    private func launch(_ links: [String]? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = (links ?? [link]).flatMap { ["-endpoint", $0] } + ["-sidebar.closedProjects", "()", "-forgetNotes"]
        app.launch()
        return app
    }

    /// Plays the Mac's part.
    @discardableResult
    private func mac(_ what: String, _ body: String = "{}", at link: String? = nil) throws -> Data {
        let parts = try XCTUnwrap(URLComponents(string: link ?? self.link))
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(parts.host ?? ""):\(parts.port ?? 80)/fixture/\(what)")))
        request.httpMethod = what == "log" ? "GET" : "POST"
        request.httpBody = Data(body.utf8)
        let done = expectation(description: what)
        nonisolated(unsafe) var answer = Data()
        URLSession.shared.dataTask(with: request) { data, _, _ in
            answer = data ?? Data()
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return answer
    }

    private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)["session-row-\(id)"].firstMatch
    }

    /// The list fetch fails three times in a row: the sessions still show
    /// within seconds, not at the next 15-second check or the one after.
    func testListArrivesAlthoughItsFetchFails() throws {
        try mac("fail", #"{"path": "/api/sessions", "times": 3, "status": 503}"#)
        let app = launch()
        XCTAssertTrue(row(app, "s_receipts").waitForExistence(timeout: 12))
    }

    /// The stream drops, and the first lists fetched after it are refused: a
    /// change nobody announced still reaches the phone.
    func testMissedChangeArrivesAfterTheStreamRestarts() throws {
        let app = launch()
        let receipts = row(app, "s_receipts")
        XCTAssertTrue(receipts.waitForExistence(timeout: 10))
        sleep(2) // the stream is open and the list followed
        try mac("quiet", #"{"id": "s_receipts", "title": "Receipts go out once"}"#)
        try mac("fail", #"{"path": "/api/sessions", "times": 2, "status": 503}"#)
        try mac("drop-streams")
        let renamed = NSPredicate(format: "label CONTAINS 'Receipts go out once'")
        expectation(for: renamed, evaluatedWith: receipts)
        waitForExpectations(timeout: 15)
    }

    /// Going to the background and coming back while the Mac is out of reach
    /// keeps the list on screen; it does not empty until the Mac answers.
    func testComingBackKeepsTheList() throws {
        let app = launch()
        XCTAssertTrue(row(app, "s_receipts").waitForExistence(timeout: 10))
        XCUIDevice.shared.press(.home)
        try mac("down", #"{"seconds": 8}"#)
        sleep(1)
        app.activate()
        sleep(4) // the first look at the Mac has failed by now
        XCTAssertTrue(row(app, "s_receipts").exists, "the list emptied while the Mac was out of reach")
        XCTAssertTrue(app.staticTexts["Can’t reach Studio"].exists)
    }

    /// The icon request fails once; the icon still arrives and is drawn.
    func testIconThatFailsOnceStillArrives() throws {
        try mac("fail", #"{"path": "/api/project/icon", "status": 503}"#)
        let app = launch()
        XCTAssertTrue(waitForIcon(app, timeout: 10), "storefront still shows its letter")
    }

    /// The icon answers late, after the sidebar was first drawn: it is drawn
    /// when it comes, not at whatever redraws the sidebar next.
    func testIconThatArrivesLateIsDrawn() throws {
        try mac("slow", #"{"path": "/api/project/icon", "seconds": 3}"#)
        let app = launch()
        XCTAssertTrue(app.descendants(matching: .any)["project-p_store"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForIcon(app, timeout: 10), "storefront still shows its letter")
    }

    /// Many sessions still list, and the ones near the top are drawn.
    func testManySessions() throws {
        try mac("many", #"{"count": 600}"#)
        let app = launch()
        XCTAssertTrue(row(app, "s_receipts").waitForExistence(timeout: 15))
    }

    /// Two Macs: both lists show, and one Mac dropping off does not take the
    /// other's sessions or, for a while, its own.
    func testTwoMacs() throws {
        guard let second = ProcessInfo.processInfo.environment["DIRI_SECOND_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SECOND_URL.")
        }
        try mac("reset", at: second)
        let app = launch([link, second])
        XCTAssertTrue(row(app, "s_receipts").waitForExistence(timeout: 10))
        XCTAssertTrue(row(app, "l_store").waitForExistence(timeout: 10), "the laptop's storefront session shares the Studio's project")
        let sidebar = app.descendants(matching: .any)["sidebar"].firstMatch
        for _ in 0 ..< 6 where !row(app, "l_bench").exists { sidebar.swipeUp() }
        XCTAssertTrue(row(app, "l_bench").exists, "the laptop's own project")
        for _ in 0 ..< 6 where !row(app, "s_receipts").exists { sidebar.swipeDown() }
        try mac("down", #"{"seconds": 20}"#, at: second)
        try mac("drop-streams", at: second)
        sleep(6)
        XCTAssertTrue(row(app, "s_receipts").exists)
        XCTAssertTrue(row(app, "l_store").exists, "one missed answer took the laptop's sessions away")
    }

    /// Storefront's icon is an orange shop; its letter tile is grey.
    private func waitForIcon(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let folder = app.descendants(matching: .any)["project-p_store"].firstMatch
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if folder.exists, Self.hasOrange(folder.screenshot().image) { return true }
            usleep(300_000)
        }
        return false
    }

    private static func hasOrange(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return false }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return false }
        var orange = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let red = Int(pixels[index]), green = Int(pixels[index + 1]), blue = Int(pixels[index + 2])
            if red > 190, (70 ... 140).contains(green), blue < 80 { orange += 1 }
        }
        return orange > 20
    }
}
