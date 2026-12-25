import XCTest

/// Opt-in, against `scripts/fixture-gateway.py`. A simulator build is not signed
/// for push, so `-pushToken` gives the app a 64-hex token, and the notification
/// itself is sent from the Mac with `xcrun simctl push booted dev.dirijor.ios <payload>`
/// while `testDenyingFromTheNotification` waits (`TEST_RUNNER_DIRI_PUSH_WAIT=1`).
@MainActor
final class PushFlowTests: XCTestCase {
    private static let fixtureToken = String(repeating: "ab", count: 32)

    private func fixture() throws -> (link: String, base: String) {
        guard let link = ProcessInfo.processInfo.environment["DIRI_SHOTS_URL"],
              let parts = URLComponents(string: link), let host = parts.host
        else { throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL.") }
        return (link, "http://\(host):\(parts.port ?? 80)")
    }

    private func launch() throws -> XCUIApplication {
        let (link, _) = try fixture()
        let app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-pushToken", Self.fixtureToken]
        app.launch()
        return app
    }

    private func get(_ url: String) throws -> [String: Any] {
        var answer: [String: Any] = [:]
        let done = expectation(description: url)
        URLSession.shared.dataTask(with: try XCTUnwrap(URL(string: url))) { data, _, _ in
            answer = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return answer
    }

    func testTurningOnNotificationsRegistersThisPhone() throws {
        let app = try launch()
        let base = try fixture().base
        app.buttons["settings"].tap()
        app.buttons["Notify me when a session needs you"].tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 5) { alert.buttons["Allow"].tap() }

        let end = Date().addingTimeInterval(15)
        var phones: [[String: Any]] = []
        while Date() < end {
            phones = try get("\(base)/fixture/push")["phones"] as? [[String: Any]] ?? []
            if !phones.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(phones.first?["token"] as? String, Self.fixtureToken)
        XCTAssertFalse((phones.first?["id"] as? String ?? "").isEmpty)
        XCTAssertFalse((phones.first?["name"] as? String ?? "").isEmpty)
    }

    /// Waits for the notification sent from the Mac, opens its actions and denies.
    func testDenyingFromTheNotification() throws {
        guard ProcessInfo.processInfo.environment["DIRI_PUSH_WAIT"] != nil else { throw XCTSkip("Set TEST_RUNNER_DIRI_PUSH_WAIT=1 and send the push.") }
        let app = try launch()
        let base = try fixture().base
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let banner = springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "Add address book")).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 90), "no notification arrived")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "banner"
        shot.lifetime = .keepAlways
        add(shot)

        banner.press(forDuration: 1.0)
        let deny = springboard.buttons["Deny"]
        XCTAssertTrue(deny.waitForExistence(timeout: 5), "no Deny action")
        XCTAssertFalse(springboard.buttons["Allow once"].exists, "blind Allow once must not be offered")
        let actions = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        actions.name = "actions"
        actions.lifetime = .keepAlways
        add(actions)
        deny.tap()

        let end = Date().addingTimeInterval(15)
        var answered = 0
        while Date() < end {
            answered = try get("\(base)/fixture/log").filter { $0.key.hasSuffix("/approval") && $0.key.contains("migrate") }
                .compactMap { $0.value as? Int }.reduce(0, +)
            if answered > 0 { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(answered, 1, "the Mac was not answered")
        _ = app
    }

    /// Waits for the notification sent from the Mac and taps it.
    func testTappingTheNotificationOpensTheSession() throws {
        guard ProcessInfo.processInfo.environment["DIRI_PUSH_WAIT"] != nil else { throw XCTSkip("Set TEST_RUNNER_DIRI_PUSH_WAIT=1 and send the push.") }
        let app = try launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let banner = springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "Add address book")).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 90), "no notification arrived")
        banner.tap()
        XCTAssertTrue(app.descendants(matching: .any)["approval-card"].waitForExistence(timeout: 10), "the session did not open")
        let opened = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        opened.name = "opened"
        opened.lifetime = .keepAlways
        add(opened)
    }
}
