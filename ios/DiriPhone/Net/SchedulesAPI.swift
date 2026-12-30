import Foundation

/// A task the Mac runs on its own. The Mac writes the words for its times and
/// runs, so the phone says the same as the Mac does.
struct Schedule: Decodable, Identifiable, Equatable, Sendable {
    /// Times are what the Mac's clock shows: a day and a minute, never an
    /// instant, because the phone may be in another time zone.
    struct When: Decodable, Equatable, Sendable {
        enum Repeat: String, Sendable {
            case once, interval, daily, weekdays, chosen
            /// A rule this form can't say. It stays as it is.
            case keep
        }
        enum Unit: String, Sendable { case minutes, hours }

        var repeats: Repeat
        /// Bit 0 is Sunday.
        var days: Int
        var minute: Int
        /// "2026-12-31"
        var day: String
        var every: Int
        var unit: Unit

        init(repeats: Repeat = .daily, days: Int = 0, minute: Int = 540, day: String = "", every: Int = 2, unit: Unit = .hours) {
            (self.repeats, self.days, self.minute, self.day, self.every, self.unit) = (repeats, days, minute, day, every, unit)
        }

        private enum CodingKeys: String, CodingKey { case `repeat`, days, minute, day, every, unit }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // A kind of rule from a newer Mac is one this form can't say.
            repeats = Repeat(rawValue: try c.decode(String.self, forKey: .repeat)) ?? .keep
            days = try c.decodeIfPresent(Int.self, forKey: .days) ?? 0
            minute = try c.decodeIfPresent(Int.self, forKey: .minute) ?? 540
            day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
            every = try c.decodeIfPresent(Int.self, forKey: .every) ?? 2
            unit = (try c.decodeIfPresent(String.self, forKey: .unit)).flatMap(Unit.init) ?? .hours
        }

        /// Only what this kind of rule uses, so changing a control that isn't
        /// on screen is no change. Nil: leave the rule alone.
        var sent: [String: AnyHashable]? {
            switch repeats {
            case .keep: nil
            case .once: ["repeat": "once", "day": day, "minute": minute]
            case .interval: ["repeat": "interval", "every": every, "unit": unit.rawValue]
            case .daily: ["repeat": "daily", "minute": minute]
            case .weekdays: ["repeat": "weekdays", "minute": minute]
            case .chosen: ["repeat": "chosen", "days": days, "minute": minute]
            }
        }
    }

    struct Run: Decodable, Identifiable, Equatable, Sendable {
        var id: String
        var state: String
        var seen: Bool
        var at: String?
        var words: String?
        var session: String?

        var failed: Bool { state == "failed" }
        var working: Bool { state == "running" }
    }

    var id: String
    var name: String
    var prompt: String
    var model: String
    var effort: String?
    var agent: String?
    var project: String?
    var projectID: String?
    var host: String?
    var arguments: String?
    var check: String?
    var checkSeconds: Int?
    var paused: Bool
    var wakeMac: Bool
    var note: String?
    var inDiri1: Bool?
    var rule: String
    var when: When
    var nextAt: Double?
    var next: String?
    var last: String?
    var failed: Bool?
    var working: Bool?
    var runs: [Run]

    private enum CodingKeys: String, CodingKey {
        case id, name, prompt, model, effort, agent, project, projectID, host, arguments, check, checkSeconds, paused, wakeMac, note, inDiri1, rule, when, nextAt, next, last, failed, working, runs
    }
}

extension Schedule {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) throws -> String? { try c.decodeIfPresent(String.self, forKey: key) }
        self.init(
            id: try c.decode(String.self, forKey: .id), name: try text(.name) ?? "", prompt: try text(.prompt) ?? "", model: try text(.model) ?? "",
            effort: try text(.effort), agent: try text(.agent), project: try text(.project), projectID: try text(.projectID), host: try text(.host),
            arguments: try text(.arguments), check: try text(.check), checkSeconds: try c.decodeIfPresent(Int.self, forKey: .checkSeconds),
            paused: try c.decode(Bool.self, forKey: .paused), wakeMac: try c.decodeIfPresent(Bool.self, forKey: .wakeMac) ?? false,
            note: try text(.note), inDiri1: try c.decodeIfPresent(Bool.self, forKey: .inDiri1), rule: try text(.rule) ?? "",
            when: try c.decode(When.self, forKey: .when), nextAt: try c.decodeIfPresent(Double.self, forKey: .nextAt), next: try text(.next),
            last: try text(.last), failed: try c.decodeIfPresent(Bool.self, forKey: .failed), working: try c.decodeIfPresent(Bool.self, forKey: .working),
            runs: try c.decodeIfPresent([Lossy<Run>].self, forKey: .runs)?.compactMap(\.value) ?? []
        )
    }
}

/// Every schedule on the Mac, and the clock their times are on.
struct ScheduleList: Decodable, Sendable {
    struct Zone: Decodable, Equatable, Sendable {
        /// Seconds east of UTC, now and half a year from now.
        var offset: Int
        var later: Int?
        var name: String?
    }

    var today: String
    var zone: Zone
    var canWake: Bool
    var wakeReady: Bool
    /// The session of the run just started.
    var session: String?
    var schedules: [Schedule]

    private enum CodingKeys: String, CodingKey { case today, zone, canWake, wakeReady, session, schedules }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        today = try c.decode(String.self, forKey: .today)
        zone = try c.decode(Zone.self, forKey: .zone)
        canWake = try c.decodeIfPresent(Bool.self, forKey: .canWake) ?? false
        wakeReady = try c.decodeIfPresent(Bool.self, forKey: .wakeReady) ?? false
        session = try c.decodeIfPresent(String.self, forKey: .session)
        schedules = try c.decode([Lossy<Schedule>].self, forKey: .schedules).compactMap(\.value)
    }

    /// Next run first; one with none comes last.
    var active: [Schedule] {
        schedules.enumerated().filter { !$0.element.paused }
            .sorted { ($0.element.nextAt ?? .infinity, $0.offset) < ($1.element.nextAt ?? .infinity, $1.offset) }.map(\.element)
    }
    var paused: [Schedule] { schedules.filter(\.paused) }

    /// The Mac's time zone in words, when its clock and this phone's differ now
    /// or in the other half of the year. Nil when they agree.
    func otherZone(phone: TimeZone = .current, now: Date = .now, locale: Locale = .current) -> String? {
        let later = now.addingTimeInterval(182 * 86400)
        if zone.offset == phone.secondsFromGMT(for: now), (zone.later ?? zone.offset) == phone.secondsFromGMT(for: later) { return nil }
        if let zone = zone.name.flatMap(TimeZone.init(identifier:)), let words = zone.localizedName(for: .generic, locale: locale) { return words }
        let minutes = abs(zone.offset) / 60
        let sign = zone.offset < 0 ? "−" : "+"
        return "GMT\(sign)\(minutes / 60)" + (minutes % 60 == 0 ? "" : String(format: ":%02d", minutes % 60))
    }
}

/// What the form holds. Only what differs from the schedule it was opened on is
/// sent, so what the form doesn't show stays as the Mac has it.
struct ScheduleDraft: Equatable {
    /// Made here once, so saving again after a lost answer is the same schedule.
    var id: String
    var name = ""
    var prompt = ""
    var projectID: String?
    var model = ""
    var effort: String?
    var when: Schedule.When

    /// A new one: every day at 9:00, as on the Mac.
    init(tomorrow: String) {
        id = "p-" + UUID().uuidString.lowercased()
        when = Schedule.When(days: 1 << (WallClock.weekday(tomorrow)), day: tomorrow)
    }

    init(_ schedule: Schedule) {
        id = schedule.id
        name = schedule.name
        prompt = schedule.prompt
        projectID = schedule.projectID
        model = schedule.model
        effort = schedule.effort
        when = schedule.when
    }

    /// The body to send. `from` is the draft as it was opened, nil for a new one.
    func body(from old: ScheduleDraft?) -> [String: Any] {
        var body: [String: Any] = [:]
        if old == nil { body["id"] = id }
        if old == nil ? !name.isEmpty : name != old?.name { body["name"] = name }
        if prompt != old?.prompt { body["prompt"] = prompt }
        if projectID != old?.projectID { body["project"] = projectID ?? "" }
        if model != old?.model, !model.isEmpty { body["model"] = model }
        if effort != old?.effort { body["effort"] = effort ?? "" }
        if let sent = when.sent, sent != old?.when.sent { body["when"] = sent as [String: Any] }
        return body
    }
}

/// Days and minutes of the Mac's clock as dates for the pickers, which are set
/// to the same made-up zone, so neither side's time zone moves them.
enum WallClock {
    static let zone = TimeZone(secondsFromGMT: 0)!
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }()

    static func date(day: String, minute: Int = 0) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: minute / 60, minute: minute % 60))
    }

    static func day(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    static func minute(_ date: Date) -> Int {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    static func tomorrow(after today: String) -> String {
        date(day: today).flatMap { calendar.date(byAdding: .day, value: 1, to: $0) }.map(day) ?? today
    }

    /// 0 is Sunday.
    static func weekday(_ day: String) -> Int {
        date(day: day).map { calendar.component(.weekday, from: $0) - 1 } ?? 1
    }
}

/// A project the Mac is making: an empty folder, or a clone.
struct ProjectJob: Decodable, Identifiable, Equatable, Sendable {
    var id: String
    var kind: String
    var name: String
    var path: String
    var state: String
    var step: String?
    var percent: Int?
    var error: String?
    var projectID: String?

    var running: Bool { state == "running" }
}

extension DiriClient {
    // MARK: - Schedules

    func schedules() async throws -> ScheduleList {
        try decode(ScheduleList.self, from: try await send(try request("/api/schedules")))
    }

    /// Every change answers with the whole list as it is after it, and is safe
    /// to send again: the ids are the phone's.
    func createSchedule(_ body: [String: Any]) async throws -> ScheduleList {
        try decode(ScheduleList.self, from: try await send(try request("/api/schedules", method: "POST", body: body)))
    }

    /// `verb`: nil for an edit, or `set`, `run`, `seen`, `delete`.
    func changeSchedule(_ id: String, _ verb: String? = nil, _ body: [String: Any] = [:]) async throws -> ScheduleList {
        let path = "/api/schedules/\(escape(id))" + (verb.map { "/\($0)" } ?? "")
        return try decode(ScheduleList.self, from: try await send(try request(path, method: "POST", body: body)))
    }

    // MARK: - Projects

    func projects() async throws -> [Project] {
        struct Payload: Decodable { var projects: [Project] }
        return try decode(Payload.self, from: try await send(try request("/api/projects"))).projects
    }

    func projectJobs() async throws -> [ProjectJob] {
        struct Payload: Decodable { var jobs: [Lossy<ProjectJob>] }
        return try decode(Payload.self, from: try await send(try request("/api/projects/new"))).jobs.compactMap(\.value)
    }

    func makeProject(id: String, name: String, parent: String, cloning address: String?) async throws -> ProjectJob {
        var body: [String: Any] = ["id": id, "kind": address == nil ? "empty" : "clone", "name": name, "parent": parent]
        if let address { body["url"] = address }
        return try decode(ProjectJob.self, from: try await send(try request("/api/projects/new", method: "POST", body: body)))
    }

    func cancelProject(_ id: String) async throws -> ProjectJob {
        try decode(ProjectJob.self, from: try await send(try request("/api/projects/new/\(escape(id))/cancel", method: "POST")))
    }
}

extension DiriClient.Failure {
    /// Nobody answered, so it may or may not have happened.
    var isLost: Bool {
        if case .daemonUnreachable = self { return true }
        if case .http(503, _) = self { return true }
        return false
    }
}

/// Asks again when the answer was lost. Only for requests that are the same
/// thing when they arrive twice.
@MainActor
func untilAnswered<T: Sendable>(tries: Int = 3, pause: Duration = .seconds(1), _ work: () async throws -> T) async throws -> T {
    var left = tries
    while true {
        left -= 1
        do {
            return try await work()
        } catch let failure as DiriClient.Failure where failure.isLost && left > 0 {
            try await Task.sleep(for: pause)
        }
    }
}

extension AppModel {
    func requireLiveClient() throws -> DiriClient {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return client
    }

    /// A run's session, taken out of the history again when it was closed.
    func openRun(_ session: String) async throws -> String {
        if self.session(session) == nil { await refresh() }
        if self.session(session) != nil { return session }
        return try await openHistory(.init(
            key: session, kind: "chat", origin: "", agent: "", section: "", action: "", title: "",
            ts: 0, archived: false, closed: true, working: false, resumable: true
        )).id
    }
}
