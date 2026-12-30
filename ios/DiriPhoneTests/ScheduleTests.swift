@testable import DiriPhone
import XCTest

@MainActor
final class ScheduleTests: XCTestCase {
    private func schedule(_ json: String) throws -> Schedule { try JSONDecoder().decode(Schedule.self, from: Data(json.utf8)) }

    private static func row(_ id: String = "s-1", paused: Bool = false, next: Int? = nil, runs: String = "", when: String = #"{"repeat":"weekdays","days":62,"minute":540,"every":2,"unit":"hours","day":"2026-12-31"}"#) -> String {
        #"{"id":"\#(id)","name":"Triage","prompt":"Look","model":"opus","effort":"high","projectID":"p1","project":"app","arguments":"--x","check":"true","checkSeconds":9,"paused":\#(paused),"wakeMac":false,"rule":"Weekdays at 9:00","when":\#(when)\#(next.map { #","nextAt":\#($0)"# } ?? ""),"runs":[\#(runs)]}"#
    }

    private static func list(_ rows: String..., zone: String = #"{"offset":32400,"later":32400,"name":"Asia/Tokyo"}"#) -> String {
        #"{"now":1,"today":"2026-12-30","zone":\#(zone),"canWake":true,"wakeReady":false,"schedules":[\#(rows.joined(separator: ","))]}"#
    }

    private func decode(_ json: String) throws -> ScheduleList { try JSONDecoder().decode(ScheduleList.self, from: Data(json.utf8)) }

    private func same(_ body: [String: Any], _ expected: [String: Any], line: UInt = #line) {
        XCTAssertEqual(body as NSDictionary, expected as NSDictionary, line: line)
    }

    // MARK: - What an edit sends

    func testOnlyWhatChangedIsSent() throws {
        let old = ScheduleDraft(try schedule(Self.row()))
        same(old.body(from: old), [:])
        var new = old
        new.name = "Morning"
        same(new.body(from: old), ["name": "Morning"])
        new = old
        new.projectID = nil
        same(new.body(from: old), ["project": ""])
        new = old
        new.when.minute = 600
        same(new.body(from: old), ["when": ["repeat": "weekdays", "minute": 600] as [String: Any]])
    }

    func testAControlThatIsNotOnScreenIsNoChange() throws {
        let old = ScheduleDraft(try schedule(Self.row()))
        var new = old
        new.when.every = 9
        new.when.days = 1
        new.when.day = "2027-01-01"
        same(new.body(from: old), [:])
        new.when.repeats = .interval
        same(new.body(from: old), ["when": ["repeat": "interval", "every": 9, "unit": "hours"] as [String: Any]])
    }

    func testARuleTheFormCannotSayStays() throws {
        for kind in ["keep", "monthly"] {
            let old = ScheduleDraft(try schedule(Self.row(when: #"{"repeat":"\#(kind)","days":62,"minute":540}"#)))
            XCTAssertEqual(old.when.repeats, .keep)
            var new = old
            new.prompt = "Look again"
            same(new.body(from: old), ["prompt": "Look again"])
            new.when.repeats = .daily
            same(new.body(from: old), ["prompt": "Look again", "when": ["repeat": "daily", "minute": 540] as [String: Any]])
        }
    }

    func testANewOneSaysAllItNeeds() {
        var draft = ScheduleDraft(tomorrow: "2026-12-31")
        draft.prompt = "Look"
        draft.model = "opus"
        same(draft.body(from: nil), ["id": draft.id, "prompt": "Look", "model": "opus", "when": ["repeat": "daily", "minute": 540] as [String: Any]])
        XCTAssertEqual(draft.when.days, 1 << 4, "a Thursday, when days are chosen")
    }

    // MARK: - The list

    func testNextFirstAndPausedApart() throws {
        let list = try decode(Self.list(Self.row("late", next: 9), Self.row("none"), Self.row("off", paused: true), Self.row("soon", next: 3)))
        XCTAssertEqual(list.active.map(\.id), ["soon", "late", "none"])
        XCTAssertEqual(list.paused.map(\.id), ["off"])
    }

    func testOneThatCannotBeReadDoesNotHideTheRest() throws {
        XCTAssertEqual(try decode(Self.list(#"{"id":4}"#, Self.row("s-2"))).schedules.map(\.id), ["s-2"])
    }

    // MARK: - Whose clock

    func testTheZoneIsNamedOnlyWhenItDiffers() throws {
        let english = Locale(identifier: "en_US")
        let winter = Date(timeIntervalSince1970: 1_798_600_000) // 30 December 2026
        func other(_ zone: String, _ phone: String) throws -> String? {
            try decode(Self.list(zone: zone)).otherZone(phone: TimeZone(identifier: phone)!, now: winter, locale: english)
        }
        let tokyo = #"{"offset":32400,"later":32400,"name":"Asia/Tokyo"}"#
        XCTAssertNil(try other(tokyo, "Asia/Tokyo"))
        XCTAssertNil(try other(tokyo, "Asia/Seoul"), "another name for the same clock")
        XCTAssertEqual(try other(tokyo, "Europe/Bucharest")?.hasPrefix("Japan"), true) // "Japan Time" or "Japan Standard Time"
        // Same clock in December, another one in June.
        XCTAssertNotNil(try other(#"{"offset":0,"later":0,"name":"Atlantic/Reykjavik"}"#, "Europe/London"))
        XCTAssertEqual(try other(#"{"offset":19800,"later":19800}"#, "Europe/London"), "GMT+5:30")
        XCTAssertEqual(try other(#"{"offset":-10800,"later":-10800}"#, "Europe/London"), "GMT−3")
    }

    func testPickersKeepTheMacsClock() throws {
        let date = try XCTUnwrap(WallClock.date(day: "2027-03-28", minute: 150)) // a time some zones skip
        XCTAssertEqual(WallClock.day(date), "2027-03-28")
        XCTAssertEqual(WallClock.minute(date), 150)
        XCTAssertEqual(WallClock.tomorrow(after: "2026-12-31"), "2027-01-01")
        XCTAssertEqual(WallClock.weekday("2026-12-27"), 0)
        XCTAssertNil(WallClock.date(day: ""))
    }

    // MARK: - Asking the Mac

    private func store(_ answers: [ScriptedMac.Answer]) -> ScheduleStore {
        ScriptedMac.start(answers)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedMac.self]
        let client = DiriClient(endpoint: .init(baseURL: URL(string: "http://scripted-mac")!, token: "t"), configuration: configuration)
        return ScheduleStore(pause: .milliseconds(5)) { client }
    }

    private func runs() -> [String] {
        ScriptedMac.requests.filter { $0.path.hasSuffix("/run") }.compactMap { $0.body["run"] as? String }
    }

    func testARunWhoseAnswerWasLostIsTheSameRun() async throws {
        let list = Self.list(Self.row())
        let store = store([.json(list), .lost, .lost, .json(list)])
        await store.load()
        await store.run(try XCTUnwrap(store.schedule("s-1")))
        XCTAssertEqual(runs().count, 3)
        XCTAssertEqual(Set(runs()).count, 1)
        XCTAssertNil(store.refusal)
        XCTAssertTrue(store.starting.isEmpty)
    }

    func testTappingAgainAfterALostAnswerAsksForTheSameRun() async throws {
        let list = Self.list(Self.row())
        let store = store([.json(list), .lost, .lost, .lost, .json(list), .json(list)])
        await store.load()
        let row = try XCTUnwrap(store.schedule("s-1"))
        await store.run(row)
        XCTAssertNotNil(store.refusal)
        await store.run(row)
        XCTAssertEqual(Set(runs()).count, 1)
        await store.run(row) // answered before, so this is another one
        XCTAssertEqual(Set(runs()).count, 2)
    }

    func testTwoTapsAreOneRun() async throws {
        let list = Self.list(Self.row())
        let store = store([.json(list), .json(list), .json(list)])
        await store.load()
        let row = try XCTUnwrap(store.schedule("s-1"))
        async let one: Void = store.run(row)
        async let two: Void = store.run(row)
        _ = await (one, two)
        XCTAssertEqual(runs().count, 1)
    }

    func testTheSwitchGoesBackWhenTheMacSaysNo() async throws {
        let store = store([.json(Self.list(Self.row(paused: true))), .json(#"{"error":"Diri 1.0 still runs this schedule","code":"diri1"}"#, 409),
                           .json(Self.list(Self.row(paused: true))), .json(Self.list(Self.row()))])
        await store.load()
        let row = try XCTUnwrap(store.schedule("s-1"))
        await store.set(row, on: true)
        XCTAssertEqual(store.schedule("s-1")?.paused, true)
        XCTAssertEqual(store.inDiri1?.id, "s-1", "asked, not said as a failure")
        XCTAssertNil(store.refusal)
        await store.load()
        await store.set(row, on: true, both: true)
        XCTAssertEqual(store.schedule("s-1")?.paused, false)
        XCTAssertEqual(ScriptedMac.requests.last?.body["both"] as? Bool, true)
    }

    func testDeletingSaysWhetherItIsGone() async throws {
        let store = store([.json(Self.list(Self.row())), .json(#"{"error":"no"}"#, 500), .json(Self.list())])
        await store.load()
        let row = try XCTUnwrap(store.schedule("s-1"))
        let first = await store.delete(row)
        XCTAssertFalse(first)
        XCTAssertNotNil(store.schedule("s-1"))
        let second = await store.delete(row)
        XCTAssertTrue(second)
        XCTAssertNil(store.schedule("s-1"))
    }

    func testChangingANewOneAfterALostAnswerIsAnEdit() async throws {
        let list = Self.list(Self.row())
        let store = store([.lost, .lost, .lost, .json(list), .json(list), .json(list)])
        var draft = ScheduleDraft(tomorrow: "2026-12-31")
        draft.prompt = "Look"
        do { try await store.save(draft, from: nil); XCTFail("nobody answered") } catch {}
        draft.prompt = "Look again"
        try await store.save(draft, from: nil)
        let sent = ScriptedMac.requests.map { [$0.path, $0.body["prompt"] as? String ?? ""] }
        XCTAssertEqual(Array(sent.suffix(2)), [["/api/schedules", "Look"], ["/api/schedules/\(draft.id)", "Look again"]])
        XCTAssertEqual(sent.count, 5)
    }

    // MARK: - New projects

    func testACloneIsNamedAsGitNamesIt() {
        XCTAssertEqual(NewProjectView.name(in: "https://github.com/acme/api.git"), "api")
        XCTAssertEqual(NewProjectView.name(in: "git@github.com:acme/api.git"), "api")
        XCTAssertEqual(NewProjectView.name(in: "git@host:api"), "api")
        XCTAssertEqual(NewProjectView.name(in: " acme/api/ "), "api")
        XCTAssertNil(NewProjectView.name(in: "acme"))
        XCTAssertNil(NewProjectView.name(in: ""))
    }

    func testANewProjectGoesBesideTheLastOne() {
        func project(_ root: String, host: String? = nil) -> Project { Project(id: root, name: nil, root: root, host: host) }
        XCTAssertEqual(NewProjectView.usualParent([project("/srv/x", host: "box"), project("/Users/sam/code/app")]), "/Users/sam/code")
        XCTAssertEqual(NewProjectView.usualParent([]), "~")
    }

    func testAJobIsRead() throws {
        let job = try JSONDecoder().decode(ProjectJob.self, from: Data(#"{"id":"p","kind":"clone","name":"api","path":"/c/api","state":"running","step":"Downloading","percent":40}"#.utf8))
        XCTAssertTrue(job.running)
        XCTAssertEqual(job.percent, 40)
    }
}

/// Answers each request with the next line of a script.
private final class ScriptedMac: URLProtocol {
    enum Answer { case json(String, Int = 200), lost }

    nonisolated(unsafe) private static var script: [Answer] = []
    nonisolated(unsafe) private static var seen: [(path: String, data: Data)] = []
    private static let lock = NSLock()

    static func start(_ answers: [Answer]) { lock.withLock { (script, seen) = (answers, []) } }

    static var requests: [(path: String, body: [String: Any])] {
        lock.withLock { seen }.map { ($0.path, (try? JSONSerialization.jsonObject(with: $0.data) as? [String: Any]) ?? [:]) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var data = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
            stream.close()
        }
        let answer = Self.lock.withLock { () -> Answer in
            Self.seen.append((request.url?.path ?? "", data))
            return Self.script.isEmpty ? .lost : Self.script.removeFirst()
        }
        switch answer {
        case .lost:
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case let .json(text, status):
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
