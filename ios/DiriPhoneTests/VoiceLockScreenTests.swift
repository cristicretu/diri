@testable import DiriPhone
import XCTest

/// Voice mode on the Lock Screen: what it says, and that its buttons only
/// ever do what voice mode could already do.
@MainActor
final class VoiceLockScreenTests: XCTestCase {
    private func shown(_ mode: VoiceMode, line: String = "Waiting for your Mac") -> VoiceActivity.ContentState? {
        .init(mode, line: line, agent: "Opus", title: "Receipts")
    }

    func testSaysWhatVoiceModeDoes() {
        var mode = VoiceMode()
        XCTAssertNil(shown(mode))
        _ = mode.handle(.turnOn(chat: "s", working: false, prompt: nil, lastTurn: ""))
        XCTAssertEqual(shown(mode, line: "Listening"), .init(phase: .listening, line: "Listening", title: "Receipts"))
        _ = mode.handle(.heard(epoch: mode.epoch, text: "my password is swordfish"))
        XCTAssertEqual(shown(mode, line: "my password is swordfish")?.line, "Listening", "what was said is on nobody's Lock Screen")
        _ = mode.handle(.silence(epoch: mode.epoch))
        XCTAssertEqual(shown(mode, line: "Sending")?.phase, .sending)
        _ = mode.handle(.delivered(0))
        XCTAssertEqual(shown(mode)?.line, "Opus is working")
        _ = mode.handle(.networkLost)
        XCTAssertEqual(shown(mode)?.line, "Waiting for your Mac")
        _ = mode.handle(.networkBack)
        _ = mode.handle(.turnFinished(chat: "s", turn: "t", reply: "Done."))
        XCTAssertEqual(shown(mode, line: "Reading the reply")?.phase, .reading)
        _ = mode.handle(.interrupted)
        XCTAssertEqual(shown(mode)?.line, "Paused")
        _ = mode.handle(.turnOff)
        XCTAssertNil(shown(mode))
    }

    /// Paused, the app sleeps and can't renew it; anything else it must renew.
    func testOnlyPausedIsBelievedForever() {
        let now = Date()
        XCTAssertNil(VoiceOnLockScreen.content(.init(phase: .paused, line: "Paused", title: ""), now: now).staleDate)
        XCTAssertEqual(VoiceOnLockScreen.content(.init(phase: .listening, line: "", title: ""), now: now).staleDate, now.addingTimeInterval(150))
        XCTAssertGreaterThan(Duration.seconds(VoiceOnLockScreen.believed), VoiceOnLockScreen.beatEvery * 2)
    }

    // MARK: - The buttons

    private func driver() throws -> VoiceDriver {
        try XCTSkipUnless(Dictation.isScripted, "Set TEST_RUNNER_DIRI_VOICE_TEST_TRANSCRIPT='|', or this would open the microphone.")
        let model = AppModel(store: MemoryStore(), transport: FakeMac.configuration())
        addTeardownBlock { @MainActor in model.setActive(false) }
        let driver = VoiceDriver(sessionID: "s", model: model, store: ChatStore(sessionID: "s", model: model))
        driver.post(.turnOn(chat: "s", working: true, prompt: nil, lastTurn: ""))
        XCTAssertEqual(driver.mode.phase, .waiting)
        return driver
    }

    func testPauseStaysUntilSomeoneGoesOn() throws {
        let driver = try driver()
        driver.control(.pause)
        XCTAssertEqual(driver.mode.phase, .paused)
        XCTAssertTrue(driver.pausedByHand)
        driver.control(.pause)
        XCTAssertTrue(driver.pausedByHand, "tapped twice")
        driver.control(.resume)
        XCTAssertNotEqual(driver.mode.phase, .paused)
        XCTAssertFalse(driver.pausedByHand)
        driver.control(.end)
        XCTAssertEqual(driver.mode.phase, .off)
        driver.control(.resume)
        XCTAssertEqual(driver.mode.phase, .off, "a late tap turned voice mode on")
    }

    /// A call pauses it too, and its end goes on by itself.
    func testACallIsNotPausedByHand() throws {
        let driver = try driver()
        driver.post(.interrupted)
        XCTAssertFalse(driver.pausedByHand)
        driver.control(.pause)
        XCTAssertFalse(driver.pausedByHand)
        driver.post(.interruptionEnded)
        XCTAssertNotEqual(driver.mode.phase, .paused)
        driver.control(.end)
    }

    func testLinks() {
        XCTAssertEqual(OutsideLink(OutsideLink.usageURL), .usage)
        XCTAssertEqual(OutsideLink.voice("s_a").flatMap(OutsideLink.init), .voice("s_a"))
        XCTAssertEqual(OutsideLink.session("r:0123456789ab").flatMap(SessionLink.id), "r:0123456789ab")
        XCTAssertNil(OutsideLink.session("a/b"))
        for raw in ["diri://usage/x", "diri://voice", "diri://voice/a/b", "diri://voice/a%20b", "https://usage", "diri://stream?host=1"] {
            XCTAssertNil(OutsideLink(URL(string: raw)!), raw)
        }
    }
}
