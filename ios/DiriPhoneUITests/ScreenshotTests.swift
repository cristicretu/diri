import XCTest

/// Opt-in: walks the app against `scripts/fixture-gateway.py` and writes a PNG
/// of each screen, for review and PR media.
///
///     scripts/fixture-gateway.py --port 7392 &
///     TEST_RUNNER_DIRI_SHOTS_URL='http://127.0.0.1:7392/?token=fixture' \
///     TEST_RUNNER_DIRI_SHOTS_DIR=/tmp/shots \
///     xcodebuild … -only-testing:DiriPhoneUITests/ScreenshotTests test
@MainActor
final class ScreenshotTests: XCTestCase {
    private var link = ""
    private var dir = ""

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let link = env["DIRI_SHOTS_URL"], let dir = env["DIRI_SHOTS_DIR"] else {
            throw XCTSkip("Set TEST_RUNNER_DIRI_SHOTS_URL and TEST_RUNNER_DIRI_SHOTS_DIR.")
        }
        self.link = link
        self.dir = dir
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    func testCaptureScreens() {
        var app = launch()
        save("sidebar")
        app.any("session-row-s_receipts").press(forDuration: 0.9)
        settle(1)
        save("row-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        settle(1)
        app.any("project-p_tide").tap()
        app.any("settled").tap()
        settle(1)
        save("sidebar-folded")
        app.any("project-p_tide").tap()
        app.any("project-filter").tap()
        settle(1)
        save("filter")
        app.terminate()

        app = launch()
        app.any("sidebar-search").tap()
        settle(1.5)
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); settle(1) }
        save("search")
        app.terminate()

        app = launch()
        app.any("new-session").tap()
        settle(1)
        save("new")
        app.any("new-permission").tap()
        settle(1)
        save("permission")
        app.terminate()
        app = launch()
        app.any("new-session").tap()
        settle(1)
        app.any("new-model").tap()
        settle(1)
        save("models")
        app.terminate()

        for session in ["s_receipts", "s_migrate", "s_palette", "s_search", "s_shell"] {
            app = launch(session)
            save("chat-\(session.dropFirst(2))")
            if session == "s_receipts" {
                app.swipeDown()
                settle(1)
                app.any("turn-steps").tap()
                settle(1)
                save("steps")
                app.any("composer-field").tap()
                settle(1)
                app.typeText("Send the correction email too")
                settle(0.5)
                save("typing")
                app.any("open-changes").tap()
                settle(1.5)
                save("changes")
            }
            app.terminate()
        }
    }

    func testCaptureHistoryAndFolders() {
        let app = launch()
        save("sidebar-with-history")
        app.any("sidebar-history").tap()
        settle(1.5)
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); settle(1) }
        save("history")
        app.any("history-field").typeText("billing")
        settle(1)
        save("history-search")
        app.any("history-close").tap()
        settle(0.8)

        app.any("sidebar-search").tap()
        settle(1)
        save("search-actions")
        app.tables.cells.staticTexts["Open folder…"].firstMatch.tap()
        settle(1)
        save("folders")
        app.any("search-field").typeText("dir")
        settle(1)
        save("folders-search")
        app.terminate()
    }

    func testCaptureToolInspectorTodosAndPlan() {
        var app = launch("s_receipts")
        app.swipeDown()
        settle(0.8)
        app.any("turn-steps").tap()
        settle(0.8)
        save("steps-inspectable")
        app.any("step-detail-4").tap()
        settle(1)
        save("tool-detail-diff")
        app.terminate()

        app = launch("s_search")
        settle(1)
        save("todos-collapsed")
        app.any("todo-toggle").tap()
        settle(0.8)
        save("todos-expanded")
        app.terminate()

        app = launch("s_tax")
        settle(1)
        save("plan-card")
        app.any("plan-expand").tap()
        settle(1)
        save("plan-sheet")
        app.terminate()
    }

    func testCaptureEffortHostsAndWorktrees() {
        var app = launch()
        app.any("new-session").tap()
        settle(1)
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); settle(0.6) }
        app.staticTexts["What can I help with?"].firstMatch.tap()
        settle(0.6)
        save("new-with-worktree")
        app.any("new-model").tap()
        settle(0.8)
        save("new-effort-menu")
        app.buttons["High"].firstMatch.tap()
        settle(0.6)
        app.any("new-worktree").tap()
        settle(0.8)
        save("new-worktree-menu")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "New worktree")).firstMatch.tap()
        settle(0.6)
        save("new-worktree-active")
        app.any("new-project").tap()
        settle(0.8)
        save("new-hosts-menu")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "build-box")).firstMatch.tap()
        settle(0.6)
        save("new-remote-host")
        app.terminate()

        app = launch("s_receipts")
        settle(1)
        app.any("chat-model").tap()
        settle(0.8)
        save("chat-effort-menu")
        app.terminate()
    }

    func testCaptureApprovalsTriageSubagentsUsageFind() throws {
        // 1. Rich approval card with inline diff preview.
        var app = launch("s_migrate")
        settle(1.2)
        save("approval-preview")
        app.terminate()

        // 2. Header triage/permission menu, in-chat Find (with matched prose visible), subagent step detail.
        app = launch("s_receipts")
        settle(1.2)
        let continuePrompt = app.buttons["Continue"].firstMatch
        if continuePrompt.waitForExistence(timeout: 0.6) {
            continuePrompt.tap()
            settle(0.4)
        }
        if app.keyboards.count > 0 {
            app.any("chat").swipeDown()
            settle(0.5)
        }

        app.any("session-menu").tap()
        settle(0.8)
        save("session-menu-triage")
        let findButton = app.buttons["Find in chat"].firstMatch
        XCTAssertTrue(findButton.waitForExistence(timeout: 3))
        findButton.tap()
        settle(0.6)
        let continueKey = app.buttons["Continue"].firstMatch
        if continueKey.waitForExistence(timeout: 0.8) {
            continueKey.tap()
            settle(0.4)
        }
        let findField = app.textFields["chat-find-field"].firstMatch
        XCTAssertTrue(findField.waitForExistence(timeout: 3))
        findField.typeText("receipt")
        settle(0.8)
        save("chat-find")
        app.any("chat-find-close").tap()
        settle(0.6)

        app.any("turn-steps").tap()
        settle(0.8)
        let subagentStep = app.any("step-detail-8")
        XCTAssertTrue(subagentStep.waitForExistence(timeout: 3))
        subagentStep.tap()
        settle(0.9)
        save("subagent-detail")
        app.buttons["Close"].firstMatch.tap()
        settle(0.7)

        // 3. Usage dashboard sheet from sidebar settings.
        app.any("show-sessions").tap()
        settle(0.8)
        app.any("settings").tap()
        settle(0.7)
        let usageAction = app.buttons["Usage and accounts"].firstMatch
        XCTAssertTrue(usageAction.waitForExistence(timeout: 3))
        usageAction.tap()
        settle(1.0)
        save("usage-sheet")
        app.terminate()
    }

    func testCaptureSteerAndMediaPreview() throws {
        // 1. Working session with queued message + desktop-matched Queue / Steer controls.
        var app = launch("s_search")
        settle(1.2)
        let continuePrompt = app.buttons["Continue"].firstMatch
        if continuePrompt.waitForExistence(timeout: 0.6) {
            continuePrompt.tap()
            settle(0.4)
        }
        save("steer-queued-row")

        // Tap Steer on the queued message -> solid "Steering next" bubble (matches desktop).
        let steerQueuedBtn = app.any("turn-action-primary")
        XCTAssertTrue(steerQueuedBtn.waitForExistence(timeout: 3))
        steerQueuedBtn.tap()
        settle(0.8)
        save("steer-queued-next")

        // Type a follow-up in the composer -> clean Queue / Steer / Stop controls.
        let composerField = app.any("composer-field")
        XCTAssertTrue(composerField.waitForExistence(timeout: 3))
        composerField.tap()
        settle(0.6)
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); settle(0.4) }
        composerField.typeText("Skip benchmarks and run unit tests")
        settle(0.6)
        save("steer-composer")
        app.terminate()

        // 2. Inline MP4 video, inline image, clickable .html link & Files tab.
        app = launch("s_media")
        settle(1.8)
        save("chat-inline-media")

        // Tap inline MP4 video -> native AVPlayerViewController.
        let inlineVideo = app.any("inline-video")
        XCTAssertTrue(inlineVideo.waitForExistence(timeout: 4))
        inlineVideo.tap()
        settle(1.4)
        save("preview-mp4")
        app.any("file-preview-close").tap()
        settle(0.8)

        // Open Changes -> Files tab -> open out/report.html live preview & source.
        app.any("open-changes").tap()
        settle(1.0)
        let filesButton = app.buttons["Files"].firstMatch
        XCTAssertTrue(filesButton.waitForExistence(timeout: 3))
        filesButton.tap()
        settle(0.9)
        save("workspace-files")

        let reportRow = app.any("workspace-file-report.html")
        XCTAssertTrue(reportRow.waitForExistence(timeout: 3))
        reportRow.tap()
        let htmlHeading = app.webViews.firstMatch.staticTexts["Checkout Latency Report"]
        XCTAssertTrue(htmlHeading.waitForExistence(timeout: 10), "HTML report should render inside WKWebView")
        settle(0.5)
        save("preview-html")

        let sourceBtn = app.buttons["Source"].firstMatch
        if sourceBtn.waitForExistence(timeout: 2) {
            sourceBtn.tap()
            settle(0.7)
            save("preview-html-source")
        }
        app.any("file-preview-close").tap()
        settle(0.6)
        app.terminate()
    }

    private func launch(_ session: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-endpoint", link, "-forgetNotes", "-chat.unsent", ""] + (session.map { ["-session", $0] } ?? [])
        app.launch()
        settle(3)
        return app
    }

    private func save(_ name: String) {
        try? XCUIScreen.main.screenshot().pngRepresentation
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}

private extension XCUIApplication {
    func any(_ id: String) -> XCUIElement { descendants(matching: .any)[id].firstMatch }
}
