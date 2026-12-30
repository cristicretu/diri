import UIKit
import XCTest
@testable import DiriPhone

@MainActor
final class MotionTests: XCTestCase {
    /// An iPhone 17 Pro: 402 pt wide, a 340 pt sidebar.
    private let travel = SheetTravel(reveal: 340, room: 62)

    // MARK: - Pulling the sheet

    func testTheSheetFollowsTheFingerUntilTheSidebarIsOut() {
        XCTAssertEqual(travel.position(finger: -50), 0, "never past the left edge")
        for x: CGFloat in [0, 1, 170, 340] { XCTAssertEqual(travel.position(finger: x), x) }
    }

    func testPastThatItGivesLessAndLessAndNeverLeavesTheScreen() {
        let steps = stride(from: 340 as CGFloat, through: 2000, by: 1).map(travel.position(finger:))
        let moves = zip(steps.dropFirst(), steps).map { $0 - $1 }
        XCTAssertEqual(moves[0], SheetTravel.give, accuracy: 0.01, "starts at a scroll view's give, not at the finger's speed")
        XCTAssertTrue(moves.allSatisfy { $0 > 0 }, "always some")
        XCTAssertTrue(zip(moves.dropFirst(), moves).allSatisfy { $0 < $1 }, "never faster than before")
        XCTAssertTrue(steps.allSatisfy { $0 < 402 })
        XCTAssertEqual(travel.position(finger: 1e7), 402, accuracy: 0.01, "which is as far as it would ever go")
    }

    func testItIsTheCurveOfAScrollView() {
        for x: CGFloat in [10, 62, 300] {
            XCTAssertEqual(travel.position(finger: 340 + x) - 340, (1 - 1 / (x * 0.55 / 62 + 1)) * 62, accuracy: 1e-9)
        }
    }

    func testASheetCaughtPastItsRestStaysPut() {
        for position: CGFloat in [0, 100, 340, 341, 360, 401] {
            XCTAssertEqual(travel.position(finger: travel.finger(position: position)), position, accuracy: 1e-6)
        }
        XCTAssertTrue(travel.finger(position: 402).isFinite)
        XCTAssertTrue(travel.finger(position: -8) == 0)
    }

    func testNoRoomIsNoGive() {
        let full = SheetTravel(reveal: 340, room: 0)
        XCTAssertEqual(full.position(finger: 500), 340)
        XCTAssertEqual(full.velocity(finger: 900, at: 341, spring: Spring(settling: 0.36)), 0)
    }

    // MARK: - Letting go

    /// The distance still to go, in closed form.
    private func left(_ spring: Spring, start: CGFloat, after t: CGFloat) -> CGFloat {
        (1 + (spring.frequency - start) * t) * exp(-spring.frequency * t)
    }

    /// What UIKit made of 0.28 s and a damping ratio of 1, read from its
    /// `CASpringAnimation`: nothing at rest moves differently.
    func testAtRestItIsTheSpringThatWasThere() {
        let spring = Spring(settling: 0.28)
        XCTAssertEqual(spring.stiffness, 1087.45, accuracy: 0.1)
        XCTAssertEqual(spring.damping, 65.95, accuracy: 0.01)
        XCTAssertEqual(left(spring, start: 0, after: 0.28), 0.001, accuracy: 1e-5)
        XCTAssertEqual(spring.animator().duration, 0.28, accuracy: 0.01, "and takes as long")
    }

    func testTheSheetKeepsItsSpeedAndNeverFliesPast() {
        let spring = Spring(settling: 0.36)
        XCTAssertEqual(spring.start(-1700, distance: -170), 10, "towards the edge")
        XCTAssertEqual(spring.start(300, distance: -20), -15, "still moving away: it turns round, as it must")
        XCTAssertEqual(spring.start(9000, distance: 0.5), 0)
        let fastest = spring.start(90_000, distance: 20)
        for step in 0 ... 200 { XCTAssertGreaterThanOrEqual(left(spring, start: fastest, after: CGFloat(step) / 200), 0) }
    }

    func testNoFlickCarriesTheSheetOffTheScreen() {
        let spring = Spring(settling: 0.36)
        for finger: CGFloat in [341, 360, 402, 900] {
            let position = travel.position(finger: finger), over = position - 340
            let speed = travel.velocity(finger: 50_000, at: position, spring: spring)
            let start = spring.start(speed, distance: -over)
            for step in 0 ... 200 {
                XCTAssertLessThanOrEqual(over * left(spring, start: start, after: CGFloat(step) / 400), 62 + 1e-6)
            }
        }
        let slow = travel.velocity(finger: 400, at: 341, spring: spring)
        XCTAssertEqual(slow, 400 * 0.55 * pow(61 / 62, 2), accuracy: 0.01, "the sheet's speed there, not the finger's")
    }

    // MARK: - Once a frame

    func testAStepperStopsWhenThereIsNothingLeft() {
        var left = 3
        let stepper = FrameStepper { left -= 1; return left > 0 }
        XCTAssertTrue(stepper.isIdle, "no display link until there is something to do")
        stepper.wake()
        XCTAssertFalse(stepper.isIdle)
        stepper.tick(); stepper.tick()
        XCTAssertFalse(stepper.isIdle)
        stepper.tick()
        XCTAssertTrue(stepper.isIdle)
        left = 1
        stepper.wake()
        XCTAssertFalse(stepper.isIdle, "and starts again")
    }

    func testARealDisplayStepsOnceAFrameAndThenNotAtAll() {
        var steps: [CFTimeInterval] = [], left = 12
        let frames = Frames()
        let stepper = FrameStepper { steps.append(CACurrentMediaTime()); left -= 1; return left > 0 }
        for _ in 0 ..< 5 { stepper.wake() }
        wait(until: { stepper.isIdle })
        XCTAssertEqual(steps.count, 12)
        XCTAssertGreaterThanOrEqual(frames.count, 11, "a frame each, however often it was woken")
        pass(0.3)
        XCTAssertEqual(steps.count, 12, "idle is idle")
        frames.stop()
    }

    func testAStepperThatIsGoneStops() {
        var steps = 0
        var stepper: FrameStepper? = FrameStepper { steps += 1; return true }
        weak let gone = stepper
        stepper?.wake()
        stepper = nil
        XCTAssertNil(gone, "its display link does not keep it")
        pass(0.1)
        XCTAssertEqual(steps, 0)
    }

    // MARK: - In the app

    /// Kept until the tests end, as the app keeps its own: a chat that is
    /// still closing looks at it.
    private static var models: [AppModel] = []
    private var model: AppModel? { Self.models.last }
    private var window: UIWindow?

    override func setUp() {
        super.setUp()
        FakeMac.reset()
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            window?.isHidden = true
            window = nil
            model?.setActive(false)
        }
        FakeMac.reset()
        super.tearDown()
    }

    /// `session` is a test's own: chats are shared across the app by their id.
    private func shell(_ session: String) throws -> ShellController {
        let store = Secrets()
        GatewayStore.save([Gateway(id: "g", name: "Studio", endpoint: FakeMac.endpoint)], to: store)
        let model = AppModel(store: store, transport: FakeMac.configuration())
        Self.models.append(model)
        model.selectedSessionID = session
        let shell = ShellController(model: model)
        // In a scene, so things really move.
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        self.window = window
        window.rootViewController = shell
        window.isHidden = false
        window.layoutIfNeeded()
        return shell
    }

    func testTheSheetIsCaughtWhereItIsAndComesToRest() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        let shell = try shell("s_sheet")
        shell.catchSheet()
        shell.pull(by: 400)
        XCTAssertEqual(shell.sheetPosition, travel.position(finger: 400), accuracy: 0.5)
        shell.letGo(velocity: -2000)
        pass(0.08)
        let moving = shell.sheetPosition
        shell.catchSheet()
        pass(0.05)
        XCTAssertEqual(shell.sheetPosition, moving, accuracy: 3, "held, where it was")
        shell.pull(by: 300)
        shell.letGo(velocity: 0)
        wait(until: { abs(shell.sheetPosition - 340) < 0.5 })
        XCTAssertTrue(shell.isSidebarOut)
    }

    /// Enough short turns that a screen above the last one holds many.
    func testTurnsOffScreenAreMadeOneAFrame() throws {
        FakeMac.sessions = [FakeMac.row("s_turns", "Turns")]
        FakeMac.messages = (0 ..< 120).map { #"{"id":"m\#($0)","role":"\#($0 % 2 == 0 ? "user" : "agent")","text":"Turn \#($0)"}"# }.joined(separator: ",")
        let shell = try shell("s_turns")
        model?.setActive(true)
        let chat = try XCTUnwrap(shell.shownController as? ChatController)
        var made: [Int] = []
        let frames = Frames { made.append(chat.turnsMade) }
        wait(until: { chat.turnsMade > 0 && !chat.isMakingTurns })
        pass(0.1)
        frames.stop()
        let first = try XCTUnwrap(made.firstIndex { $0 > 0 })
        let steps = zip(made[first...].dropFirst(), made[first...]).map { $0 - $1 }
        XCTAssertGreaterThan(steps.reduce(0, +), 5, "there were some to make")
        XCTAssertLessThanOrEqual(steps.max() ?? 0, 1, "\(made)")
        XCTAssertFalse(chat.isMakingTurns, "and the display link sleeps")

        // Turns scrolled away wait hidden, and each is shown once wherever the reader goes.
        let scroll = try XCTUnwrap(chat.view.subviews.first { $0.accessibilityIdentifier == "chat" } as? UIScrollView)
        let end = scroll.contentOffset.y
        for y in [end / 2, 0, end / 3, end] {
            scroll.contentOffset.y = y
            wait(until: { !chat.isMakingTurns })
            let turns = scroll.subviews.flatMap(\.subviews).filter { $0 is TurnView && !$0.isHidden }.sorted { $0.frame.minY < $1.frame.minY }
            XCTAssertEqual(turns.count, chat.turnsMade)
            XCTAssertTrue(turns.contains { $0.frame.intersects(scroll.bounds) })
            for (one, next) in zip(turns, turns.dropFirst()) { XCTAssertLessThanOrEqual(one.frame.maxY, next.frame.minY) }
        }
    }

    // MARK: -

    private func pass(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func wait(until done: () -> Bool) {
        let end = Date().addingTimeInterval(20)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertTrue(done())
    }
}

/// Counts the display's frames beside what is being tested.
@MainActor
private final class Frames: NSObject {
    private(set) var count = 0
    private let onFrame: () -> Void
    private var link: CADisplayLink?

    init(_ onFrame: @escaping () -> Void = {}) {
        self.onFrame = onFrame
        super.init()
        link = CADisplayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
    }

    func stop() { link?.invalidate() }

    @objc private func tick() {
        count += 1
        onFrame()
    }
}

private final class Secrets: SecretStore, @unchecked Sendable {
    var items: [String: Data] = [:]
    func read(_ account: String) -> Data? { items[account] }
    func write(_ account: String, _ data: Data?) -> Bool {
        items[account] = data
        return true
    }
}
