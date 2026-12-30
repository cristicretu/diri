@testable import DiriPhone
import SwiftUI
import WidgetKit
import XCTest

/// What the widgets say, from a fresh answer until long after the last one.
final class WidgetTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_798_700_400) // 31 December 2026, 07:00 UTC
    private let studio = Gateway(id: "g", name: "studio", endpoint: FakeMac.endpoint)
    private let laptop = Gateway(id: "l", name: "laptop", endpoint: FakeMac.endpoint)
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    override func setUp() { FakeMac.reset() }
    override func tearDown() { FakeMac.reset() }

    private func row(_ id: String, _ state: SessionsSnapshot.State, at: Double = 1) -> SessionsSnapshot.Row {
        .init(id: id, title: id, project: "app", kind: "claude-code", state: state, at: at)
    }

    private func mac(_ id: String, _ rows: [SessionsSnapshot.Row], at: Date? = nil) -> SessionsSnapshot.Mac {
        .init(id: id, name: id == "g" ? "Studio" : "Laptop", at: at ?? now, rows: rows, counts: Dictionary(grouping: rows, by: \.state.rawValue).mapValues(\.count))
    }

    private func shown(_ moments: [SessionsTimeline.Moment], after minutes: Double) -> SessionsContent {
        moments.last { $0.date <= now.addingTimeInterval(minutes * 60) }!.content
    }

    // MARK: - Sessions

    func testOnlyWhatIsNewsIsShown() throws {
        let busy = { (id: String, more: String) in
            FakeMac.row(id, id).replacingOccurrences(of: #""status":{"idle":{}}"#, with: #""status":{"working":{}}\#(more)"#)
        }
        let rows = [busy("s_works", ""), busy("s_settled", #","settled":true"#), busy("s_later", #","snoozedUntil":99999999999999"#), FakeMac.row("s_seen", "seen").replacingOccurrences(of: #""pinned""#, with: #""lastSeenAt":3,"pinned""#)]
        let list = try JSONDecoder().decode(DiriClient.SessionsResponse.self, from: Data(
            #"{"host":"Studio","sessions":[\#(rows.joined(separator: ","))],"projects":[{"id":"/c/app","name":"storefront"}]}"#.utf8))
        let mac = SessionsSnapshot.mac(studio, list, now: now)
        XCTAssertEqual(mac.rows.map(\.id), ["s_works"])
        XCTAssertEqual(mac.rows.first?.project, "storefront")
        XCTAssertEqual(mac.counts, ["working": 1])
    }

    func testWhatNeedsSomeoneIsOnTop() {
        let rows = [row("w", .working, at: 9), row("f", .finished), row("old", .needsYou, at: 1), row("new", .needsYou, at: 2), row("x", .failed)]
        XCTAssertEqual(SessionsSnapshot.ordered(rows).map(\.id), ["new", "old", "x", "f", "w"])
    }

    /// Under "1 needs you" stands that one, not also what merely works.
    func testTheHeadlineCountsWhatIsUnderIt() {
        XCTAssertEqual(SessionsContent.example.headline, "1 needs you")
        XCTAssertEqual(SessionsContent.example.headlined.map(\.title), ["Send each receipt once"])
        XCTAssertEqual(SessionsContent.example.rest, "1 finished, 1 working")
        XCTAssertNil(SessionsContent(kind: .sessions, rows: [row("w", .working)], counts: [.working: 1]).rest)
    }

    func testAnAnswerGetsOlder() {
        let plan = SessionsTimeline.plan([studio], ["g": .value(mac("g", [row("a", .needsYou), row("b", .needsYou)]))], last: nil, now: now)
        let fresh = shown(plan.moments, after: 10)
        XCTAssertEqual(fresh.headline, "2 need you")
        XCTAssertNil(fresh.footer)
        XCTAssertEqual(shown(plan.moments, after: 45).footer, "As of 45 min ago")
        XCTAssertEqual(shown(plan.moments, after: 200).footer, "As of 3 h ago")
        let useless = shown(plan.moments, after: 25 * 60)
        XCTAssertEqual(useless.kind, .unreachable)
        XCTAssertEqual(useless.plain, "Can’t reach your Mac")
        XCTAssertEqual(useless.footer, "Last seen 1 d ago")
        XCTAssertGreaterThanOrEqual(plan.next.timeIntervalSince(now), 20 * 60, "iOS allows some 40 to 70 looks a day")
    }

    func testAMacThatStoppedAnswering() {
        let last = SessionsSnapshot(macs: [mac("g", [row("a", .working)], at: now - 600)])
        let plan = SessionsTimeline.plan([studio], [:], last: last, now: now)
        XCTAssertEqual(shown(plan.moments, after: 0).rows.map(\.id), ["a"])
        XCTAssertEqual(shown(plan.moments, after: 0).footer, "As of 10 min ago")
        XCTAssertEqual(shown(plan.moments, after: 55).kind, .unreachable, "a session an hour old says nothing about now")
        XCTAssertEqual(plan.keep, last)
        XCTAssertEqual(SessionsTimeline.plan([studio], [:], last: nil, now: now).moments.map(\.content), [.init(kind: .unreachable)])
    }

    func testOneMacOfTwoIsSilent() {
        let last = SessionsSnapshot(macs: [mac("l", [row("old", .working)], at: now - 600)])
        let plan = SessionsTimeline.plan([studio, laptop], ["g": .value(mac("g", [row("a", .finished)]))], last: last, now: now)
        XCTAssertEqual(plan.moments[0].content.rows.map(\.id), ["a"])
        XCTAssertEqual(plan.moments[0].content.footer, "Laptop isn’t answering")
        XCTAssertEqual(plan.keep.macs.count, 2)
    }

    func testRefusedAndUnpaired() {
        let refused = SessionsTimeline.plan([studio], ["g": .refused], last: SessionsSnapshot(macs: [mac("g", [row("a", .working)])]), now: now)
        XCTAssertEqual(refused.moments.map(\.content.kind), [.refused])
        XCTAssertEqual(refused.keep.macs, [], "what an unpaired iPhone once saw is dropped")
        XCTAssertEqual(SessionsTimeline.plan([], [:], last: nil, now: now).moments.map(\.content.kind), [.unpaired])
        let quiet = SessionsTimeline.plan([studio], ["g": .value(mac("g", []))], last: nil, now: now)
        XCTAssertEqual(quiet.moments[0].content.plain, "Nothing working or waiting")
    }

    func testAsksEveryMacAndNeverThrows() async {
        let live = await WidgetFetch.sessions([studio], now: now, transport: FakeMac.configuration())
        guard case let .value(mac) = live["g"] else { return XCTFail("\(live)") }
        XCTAssertEqual(mac.name, "Studio")
        FakeMac.fail("/api/sessions", times: 1, status: 401)
        let refused = await WidgetFetch.sessions([studio], now: now, transport: FakeMac.configuration())
        guard case .refused = refused["g"] else { return XCTFail("\(refused)") }
        FakeMac.fail("/api/sessions", times: 1, status: 0)
        let silent = await WidgetFetch.sessions([studio], now: now, transport: FakeMac.configuration())
        guard case .silent = silent["g"] else { return XCTFail("\(silent)") }
    }

    // MARK: - Usage

    private func usage(at: Date) -> UsageSnapshot {
        UsageSnapshot(gateway: "g", cost: 6.4, tokens: 8_200_000, turns: 31, costs: [1, 2, 6.4], now: at)
    }

    private func content(_ plan: UsageTimeline.Plan, after hours: Double) -> UsageContent {
        plan.moments.last { $0.date <= now.addingTimeInterval(hours * 3600) }!.content
    }

    func testYesterdaysSpendIsNotTodays() {
        let plan = UsageTimeline.plan([studio], .usage(usage(at: now)), last: nil, now: now, calendar: utc)
        XCTAssertEqual(content(plan, after: 1).day, "Today")
        XCTAssertNil(content(plan, after: 1).footer)
        XCTAssertEqual(content(plan, after: 2).footer, "As of 2 h ago")
        XCTAssertEqual(content(plan, after: 16.9).day, "Today")
        XCTAssertEqual(content(plan, after: 17).day, "Yesterday", "a new day began at midnight")
        XCTAssertEqual(content(plan, after: 24).kind, .unreachable)
        let late = UsageTimeline.plan([studio], .usage(usage(at: now)), last: nil, now: now.addingTimeInterval(16.8 * 3600), calendar: utc)
        XCTAssertEqual(late.next, now.addingTimeInterval(17 * 3600 + 120), "asked again just after midnight")
    }

    func testUsageOfASilentMacSaysItsAge() {
        let last = usage(at: now - 1200)
        let plan = UsageTimeline.plan([studio], .unreachable, last: last, now: now, calendar: utc)
        XCTAssertEqual(content(plan, after: 0).kind, .usage(last))
        XCTAssertEqual(content(plan, after: 0).footer, "As of 20 min ago")
        XCTAssertEqual(UsageTimeline.plan([laptop], .unreachable, last: last, now: now).moments.map(\.content.kind), [.unreachable], "from a Mac unpaired since")
        XCTAssertNil(UsageTimeline.plan([studio], .refused, last: last, now: now).keep)
    }

    func testAsksForUsage() async {
        FakeMac.on("/api/usage") { _, _ in
            (200, #"{"today":{"costUsd":1.5,"inputTokens":1,"outputTokens":2,"cacheReadTokens":3,"cacheWriteTokens":4,"turns":2,"cacheSavingsUsd":0},"providers":[],"models":[],"days":[{"dayUnix":1,"costUsd":1.5,"tokens":10,"turns":2}]}"#)
        }
        guard case let .usage(snapshot) = await WidgetFetch.usage([studio], now: now, transport: FakeMac.configuration()) else { return XCTFail() }
        XCTAssertEqual(snapshot.tokens, 10)
        XCTAssertEqual(snapshot.gateway, "g")
        FakeMac.on("/api/usage", nil)
        let old = await WidgetFetch.usage([studio], now: now, transport: FakeMac.configuration())
        XCTAssertEqual(old, .tooOld)
        FakeMac.fail("/api/health", times: 1, status: 401)
        let refused = await WidgetFetch.usage([studio], now: now, transport: FakeMac.configuration())
        XCTAssertEqual(refused, .refused)
        let unpaired = await WidgetFetch.usage([], now: now)
        XCTAssertEqual(unpaired, .unpaired)
    }

    func testRemembersAndForgets() {
        let memory = WidgetMemory(folder: FileManager.default.temporaryDirectory.appendingPathComponent("widget-\(UUID().uuidString)"))
        XCTAssertNil(memory.read(UsageSnapshot.self, "usage.json"))
        memory.write(usage(at: now), "usage.json")
        XCTAssertEqual(memory.read(UsageSnapshot.self, "usage.json"), usage(at: now))
        memory.write(UsageSnapshot?.none, "usage.json")
        XCTAssertNil(memory.read(UsageSnapshot.self, "usage.json"))
    }

    // MARK: - Pictures

    /// Draws every widget and the Lock Screen card, and saves them where
    /// `DIRI_SHOTS_DIR` says. Real ones are only seen on a Home Screen.
    @MainActor
    func testDrawsEachOne() throws {
        let long = SessionsContent(kind: .sessions, rows: SessionsContent.example.rows + [
            .init(id: "long", title: "Rename every import that still points at the old billing package", project: "storefront-with-a-long-name", kind: "codex", state: .failed, at: 0),
        ], counts: [.needsYou: 12, .failed: 1, .finished: 1, .working: 1], age: "3 h ago")
        let usage = UsageContent(kind: .usage(UsageSnapshot(gateway: "g", cost: 1284.5, tokens: 982_400_000, turns: 1204, costs: [310, 780, 520, 90, 0, 460, 1284.5], unpriced: 9)), day: "Yesterday", age: "11 h ago")
        let sizes: [(WidgetFamily, CGSize, String)] = [
            (.systemSmall, CGSize(width: 158, height: 158), "small"), (.systemMedium, CGSize(width: 338, height: 158), "medium"),
            (.systemLarge, CGSize(width: 338, height: 354), "large"), (.accessoryRectangular, CGSize(width: 160, height: 72), "rectangular"),
            (.accessoryCircular, CGSize(width: 72, height: 72), "circular"), (.accessoryInline, CGSize(width: 220, height: 24), "inline"),
        ]
        for (family, size, name) in sizes {
            for (content, state) in [(SessionsContent.example, "example"), (long, "long"), (.init(kind: .refused), "refused"), (.init(kind: .sessions), "quiet"),
                                     (.init(kind: .unreachable, age: "2 h ago"), "unreachable")] {
                try draw(SessionsWidgetView(content: content, family: family), size, family, "sessions-\(name)-\(state)")
            }
            if family == .systemLarge || family == .accessoryCircular { continue }
            for (content, state) in [(UsageContent.example, "example"), (usage, "long"), (.init(kind: .tooOld), "old")] {
                try draw(UsageWidgetView(content: content, family: family), size, family, "usage-\(name)-\(state)")
            }
        }
        for phase in [VoiceActivity.ContentState.Phase.listening, .sending, .working, .reading, .paused] {
            let state = VoiceActivity.ContentState(phase: phase, line: phase == .working ? "Opus 5.5 is working" : phase.word, title: "Send each receipt once")
            try draw(VoiceCard(state: state, sessionID: "s", isStale: false).padding(16), CGSize(width: 370, height: 84), nil, "voice-\(phase.rawValue)")
        }
        try draw(VoiceCard(state: .init(phase: .listening, line: "Listening", title: "Send each receipt once"), sessionID: "s", isStale: true).padding(16),
                 CGSize(width: 370, height: 84), nil, "voice-stale")
    }

    @MainActor
    private func draw(_ view: some View, _ size: CGSize, _ family: WidgetFamily?, _ name: String) throws {
        let onLockScreen = [.accessoryRectangular, .accessoryCircular, .accessoryInline].contains(family)
        for scheme in onLockScreen ? [ColorScheme.dark] : [.light, .dark] {
            for text in family == nil || onLockScreen ? [DynamicTypeSize.large] : [.large, .accessibility1] {
                let margin: CGFloat = onLockScreen || family == nil ? 0 : 16
                let renderer = ImageRenderer(content: view
                    .padding(margin)
                    .frame(width: size.width, height: size.height)
                    .background(onLockScreen ? Color.black : Tokens.Ink.background)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, text))
                renderer.scale = 3
                let image = try XCTUnwrap(renderer.uiImage, name)
                XCTAssertEqual(image.size, size)
                guard let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] else { continue }
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                let file = "\(name)-\(scheme == .dark ? "dark" : "light")\(text == .large ? "" : "-largetext").png"
                try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
            }
        }
    }
}
