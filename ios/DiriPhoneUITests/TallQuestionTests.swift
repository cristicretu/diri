import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`: a question whose options are
/// taller than the screen. Uses the same variables as `SizeTests`.
@MainActor
final class TallQuestionTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
    }

    override func tearDown() async throws {
        app?.terminate()
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
        if ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] != nil { try mac("reset") }
    }

    private static let largest = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    private func launch(of ask: String, _ arguments: [String] = []) throws {
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.")
        }
        try mac("reset")
        try mac("tall-ask", #"{"id": "s_palette", "of": "\#(ask)"}"#)
        app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-sidebar.closedProjects", "()", "-forgetNotes", "-session", "s_palette"] + arguments
        app.launch()
        XCTAssertTrue(option("Load on first use").waitForExistence(timeout: 10))
        settle(1)
    }

    private func url(_ path: String) throws -> URL {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"].flatMap(URLComponents.init(string:)))
        return try XCTUnwrap(URL(string: "http://\(link.host ?? ""):\(link.port ?? 80)\(path)"))
    }

    @discardableResult
    private func mac(_ what: String, _ body: String = "{}") throws -> Data {
        var request = URLRequest(url: try url("/fixture/\(what)"))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        return load(request)
    }

    private func load(_ request: URLRequest) -> Data {
        let done = expectation(description: request.url?.path ?? "")
        nonisolated(unsafe) var answer = Data()
        URLSession.shared.dataTask(with: request) { data, _, _ in answer = data ?? Data(); done.fulfill() }.resume()
        wait(for: [done], timeout: 10)
        return answer
    }

    private func settle(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    private func option(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label + ",")).firstMatch
    }

    private var field: XCUIElement { app.textViews["composer-field"].firstMatch }

    /// Brings up the on-screen keyboard. A simulator that has been sent hardware
    /// keys hides it, and still says there is one, unless told not to:
    /// `simctl spawn <device> defaults write com.apple.Preferences AutomaticMinimizationEnabled -bool false`
    private func typeWords() {
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1.5) { app.buttons["Continue"].tap() }
        settle(2)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists, "no keyboard")
        XCTAssertGreaterThan(app.windows.firstMatch.frame.intersection(keyboard.frame).height, 100, "the keyboard is not on screen")
        XCTAssertLessThanOrEqual(field.frame.maxY, keyboard.frame.minY, "the composer sits on the keyboard")
    }

    private func save(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] else { return }
        let device = (ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? "device").lowercased().replacingOccurrences(of: " ", with: "-")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(device)-\(name).png"))
    }

    private var list: XCUIElement { app.scrollViews["question-options"].firstMatch }

    /// Everything that stays put is on screen and can be tapped.
    private func checkCard(_ step: String, question: String, file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch.frame
        let title = app.staticTexts[question].firstMatch, close = app.buttons["Dismiss"].firstMatch
        XCTAssertTrue(window.contains(title.frame), "\(step): the question, \(title.frame)", file: file, line: line)
        XCTAssertTrue(window.contains(close.frame) && close.isHittable, "\(step): the close button, \(close.frame)", file: file, line: line)
        XCTAssertTrue(window.contains(field.frame) && field.isHittable, "\(step): the composer, \(field.frame)", file: file, line: line)
        XCTAssertGreaterThan(list.frame.height, 40, "\(step): some of the options", file: file, line: line)
        XCTAssertLessThanOrEqual(list.frame.maxY, field.frame.minY, "\(step): above the composer", file: file, line: line)
    }

    /// Scrolls, starting on an option as a thumb would, until the end of `row` shows.
    private func scroll(to row: XCUIElement, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0 ..< 60 where row.frame.maxY > list.frame.maxY + 1 {
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
            from.press(forDuration: 0.02, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)))
        }
        settle(0.5)
        XCTAssertLessThanOrEqual(row.frame.maxY, list.frame.maxY + 1, "\(step): its last line shows", file: file, line: line)
        XCTAssertTrue(row.isHittable, "\(step): it can be tapped", file: file, line: line)
    }

    /// Near the last line of `row`, where it was cut off before.
    private func tapEnd(of row: XCUIElement) {
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1)).withOffset(CGVector(dx: 0, dy: -14)).tap()
    }

    /// The answers the Mac has, as "question: answer".
    private func answers() throws -> [String] {
        var request = URLRequest(url: try url("/api/session/s_palette/messages"))
        request.setValue("fixture", forHTTPHeaderField: "X-Diri-Token")
        let object = try JSONSerialization.jsonObject(with: load(request))
        let messages = try XCTUnwrap((object as? [String: Any])?["messages"] as? [[String: Any]])
        return messages.flatMap { $0["asked"] as? [[String: Any]] ?? [] }.map { "\($0["question"] ?? ""): \($0["answer"] ?? "")" }
    }

    private static let first = "How should the header load its menus on every page type, from the home page to checkout?"
    private static let second = "Which pages should change first?"

    /// Answers both questions with their last option.
    private func answerWithTheLast(_ step: String) throws {
        checkCard(step, question: Self.first)
        let last = option("Decide later")
        scroll(to: last, step)
        checkCard("\(step), scrolled", question: Self.first)
        save("\(step)-end")
        tapEnd(of: last)
        XCTAssertTrue(app.staticTexts[Self.second].waitForExistence(timeout: 5), "\(step): on to the next question")
        settle(0.5)
        checkCard("\(step), second", question: Self.second)
        XCTAssertTrue(app.buttons["Back"].isHittable)
        let group = option("Group 8")
        scroll(to: group, "\(step), second")
        tapEnd(of: group)
        XCTAssertTrue(group.isSelected)
        save("\(step)-second-end")
        app.buttons["question-next"].tap()
        XCTAssertTrue(group.waitForNonExistence(timeout: 10), "\(step): sent")
        XCTAssertEqual(try answers(), ["\(Self.first): Decide later", "\(Self.second): Group 8"], step)
    }

    // MARK: - Reaching every option

    func testTheLastOptionAnswers() throws {
        try launch(of: "many")
        XCTAssertGreaterThan(app.buttons["Dismiss"].frame.minY, app.windows.firstMatch.frame.height * 0.2, "some of the chat stays in sight")
        try answerWithTheLast("upright")
    }

    func testTheLastOptionAnswersAboveTheKeyboard() throws {
        try launch(of: "many")
        typeWords()
        try answerWithTheLast("keyboard")
    }

    func testTheLastOptionAnswersInTheLargestText() throws {
        try launch(of: "many", Self.largest)
        try answerWithTheLast("largest")
    }

    /// No room for the question and an option: they scroll together.
    func testTheLastOptionAnswersInTheLargestTextAboveTheKeyboard() throws {
        try launch(of: "many", Self.largest)
        typeWords()
        XCTAssertTrue(app.buttons["Dismiss"].isHittable && field.isHittable)
        let last = option("Decide later")
        scroll(to: last, "largest keyboard")
        save("largest-keyboard-end")
        tapEnd(of: last)
        XCTAssertTrue(app.staticTexts[Self.second].waitForExistence(timeout: 5))
        settle(0.5)
        XCTAssertTrue(app.buttons["Back"].isHittable, "Back stays in sight")
    }

    func testTheLastOptionAnswersOnItsSide() throws {
        try launch(of: "many")
        XCUIDevice.shared.orientation = .landscapeLeft
        settle(2)
        try answerWithTheLast("side")
    }

    func testAnOptionLongerThanTheScreen() throws {
        try launch(of: "one")
        let row = option("Load on first use")
        XCTAssertGreaterThan(row.frame.height, list.frame.height)
        checkCard("one", question: "How should the header load its menus?")
        scroll(to: row, "one")
        save("one-end")
        tapEnd(of: row)
        XCTAssertTrue(row.waitForNonExistence(timeout: 10), "sent")
        XCTAssertEqual(try answers(), ["How should the header load its menus?: Load on first use"])
    }

    func testGoingBackShowsThePick() throws {
        try launch(of: "many")
        scroll(to: option("Keep the old scripts"), "first")
        option("Keep the old scripts").tap()
        XCTAssertTrue(app.staticTexts[Self.second].waitForExistence(timeout: 5))
        app.buttons["Back"].tap()
        XCTAssertTrue(app.staticTexts[Self.first].waitForExistence(timeout: 5))
        settle(0.5)
        let row = option("Keep the old scripts")
        XCTAssertTrue(row.isSelected && row.isHittable)
        XCTAssertTrue(list.frame.insetBy(dx: 0, dy: -1).contains(row.frame), "\(row.frame) in \(list.frame)")
    }

    // MARK: - Pictures

    /// In the simulator's appearance: `simctl ui <device> appearance dark`.
    func testScreens() throws {
        for ask in ["many", "one"] {
            try launch(of: ask)
            save(ask)
            typeWords()
            save("\(ask)-keyboard")
            app.terminate()
        }
        try launch(of: "many", Self.largest)
        save("many-largest")
        typeWords()
        save("many-largest-keyboard")
        app.terminate()
        try launch(of: "many")
        XCUIDevice.shared.orientation = .landscapeLeft
        settle(2)
        save("many-side")
        typeWords()
        save("many-side-keyboard")
    }
}
