import Foundation
import Observation

/// The Mac's schedules while the Scheduled page is open.
@MainActor @Observable
final class ScheduleStore {
    private(set) var list: ScheduleList?
    /// Why the first list didn't come. Later ones that don't are tried again.
    private(set) var problem: String?
    /// Something asked for that did not happen, in the Mac's words.
    var refusal: String?
    /// A schedule Diri 1.0 still runs: turning it on here asks first.
    var inDiri1: Schedule?
    /// Schedules whose run was asked for and not answered yet.
    private(set) var starting: Set<String> = []

    @ObservationIgnored private let client: () throws -> DiriClient
    @ObservationIgnored private let pause: Duration
    /// Changes sent and answered, so a list asked for before one can't undo it.
    @ObservationIgnored private var changes = 0
    @ObservationIgnored private var waiting = 0
    @ObservationIgnored private var overlapped = false
    @ObservationIgnored private var unanswered: ScheduleDraft?
    /// The run a tap asked for, by schedule, while nobody has said it started.
    @ObservationIgnored private var asked: [String: (run: String, at: Date)] = [:]

    init(pause: Duration = .seconds(1), client: @escaping () throws -> DiriClient) {
        self.client = client
        self.pause = pause
    }

    func schedule(_ id: String) -> Schedule? { list?.schedules.first { $0.id == id } }

    func load() async {
        let before = changes
        do {
            let new = try await client().schedules()
            guard before == changes, waiting == 0 else { return }
            take(new)
        } catch {
            guard !Task.isCancelled else { return }
            if list == nil { problem = Self.words(error) }
        }
    }

    private func take(_ new: ScheduleList) {
        list = new
        problem = nil
        for (id, ask) in asked where new.schedules.first(where: { $0.id == id })?.runs.contains(where: { $0.id == ask.run }) == true {
            asked[id] = nil
        }
    }

    /// Sends a change and shows the list as it is after it.
    private func change(_ work: (DiriClient) async throws -> ScheduleList) async throws {
        waiting += 1
        if waiting > 1 { overlapped = true }
        let answer: Result<ScheduleList, Error>
        do { answer = .success(try await untilAnswered(pause: pause) { try await work(client()) }) } catch { answer = .failure(error) }
        waiting -= 1
        changes += 1
        if case let .success(new) = answer, !overlapped { take(new) }
        // Two at once can be answered in either order, so ask how it ended.
        if overlapped, waiting == 0 {
            overlapped = false
            await load()
        }
        _ = try answer.get()
    }

    func save(_ draft: ScheduleDraft, from old: ScheduleDraft?) async throws {
        guard let old else { return try await create(draft) }
        guard !draft.body(from: old).isEmpty else { return }
        try await change { try await $0.changeSchedule(draft.id, nil, draft.body(from: old)) }
    }

    /// One whose answer was lost may be on the Mac already, as it was then. So
    /// it is asked for again as it was, and what changed since is an edit.
    private func create(_ draft: ScheduleDraft) async throws {
        let first = unanswered?.id == draft.id ? unanswered! : draft
        do {
            try await change { try await $0.createSchedule(first.body(from: nil)) }
        } catch {
            unanswered = (error as? DiriClient.Failure)?.isLost == true ? first : nil
            throw error
        }
        unanswered = first
        try await save(draft, from: first)
        unanswered = nil
    }

    /// The switch moves at once, and back when the Mac says no.
    func set(_ schedule: Schedule, on: Bool, both: Bool = false) async {
        let index = list?.schedules.firstIndex { $0.id == schedule.id }
        if let index { list?.schedules[index].paused = !on }
        do {
            try await change { try await $0.changeSchedule(schedule.id, "set", both ? ["paused": !on, "both": true] : ["paused": !on]) }
        } catch {
            putBack(schedule.id) { $0.paused = on }
            if case let .conflict(body) = error as? DiriClient.Failure, Self.code(in: body) == "diri1" {
                inDiri1 = schedule
            } else {
                refusal = Self.words(error)
            }
        }
    }

    func set(_ schedule: Schedule, wakes: Bool) async {
        if let index = list?.schedules.firstIndex(where: { $0.id == schedule.id }) { list?.schedules[index].wakeMac = wakes }
        do {
            try await change { try await $0.changeSchedule(schedule.id, "set", ["wakeMac": wakes]) }
        } catch {
            putBack(schedule.id) { $0.wakeMac = !wakes }
            refusal = Self.words(error)
        }
    }

    private func putBack(_ id: String, _ edit: (inout Schedule) -> Void) {
        guard var list, let index = list.schedules.firstIndex(where: { $0.id == id }) else { return }
        edit(&list.schedules[index])
        self.list = list
    }

    /// One tap is one run, however often it has to be sent. A tap soon after
    /// one whose answer was lost asks for that same run again.
    func run(_ schedule: Schedule, now: Date = .now) async {
        guard starting.insert(schedule.id).inserted else { return }
        defer { starting.remove(schedule.id) }
        let run = asked[schedule.id].flatMap { now.timeIntervalSince($0.at) < 120 ? $0.run : nil } ?? "r-" + UUID().uuidString.lowercased()
        asked[schedule.id] = (run, now)
        do {
            try await change { try await $0.changeSchedule(schedule.id, "run", ["run": run]) }
            asked[schedule.id] = nil
        } catch {
            if (error as? DiriClient.Failure)?.isLost != true { asked[schedule.id] = nil }
            refusal = Self.words(error)
        }
    }

    func saw(_ run: Schedule.Run, of schedule: Schedule) async {
        guard !run.seen else { return }
        _ = try? await change { try await $0.changeSchedule(schedule.id, "seen", ["run": run.id]) }
    }

    /// False when it is still there.
    func delete(_ schedule: Schedule) async -> Bool {
        do {
            try await change { try await $0.changeSchedule(schedule.id, "delete") }
            return true
        } catch {
            refusal = Self.words(error)
            return false
        }
    }

    static func words(_ error: Error) -> String {
        (error as? DiriClient.Failure)?.sentence ?? error.localizedDescription
    }

    private static func code(in body: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["code"] as? String
    }
}
