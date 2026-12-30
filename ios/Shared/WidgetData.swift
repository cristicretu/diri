import Foundation

/// What the widgets last heard, and what they show of it as it gets older.
/// iOS decides when a widget may ask again, so every answer comes with the
/// ways it will have to be shown until then.
enum WidgetClock {
    /// An answer older than this says how old it is.
    static let fresh: TimeInterval = 30 * 60
    /// Past this it says nothing about now, and isn't shown.
    static let useless: TimeInterval = 24 * 3600

    /// Moments at which an answer from `at` starts to read differently.
    static func moments(from at: Date, after now: Date) -> [Date] {
        let minutes: [Double] = [30, 45, 60, 90, 120, 180, 240, 360, 480, 720, 1080, 1440]
        return minutes.map { at.addingTimeInterval($0 * 60) }.filter { $0 > now }
    }

    /// "40 min ago", "3 h ago".
    static func ago(_ at: Date, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(at) / 60))
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes) min ago" }
        return minutes < 24 * 60 ? "\(minutes / 60) h ago" : "\(minutes / (24 * 60)) d ago"
    }
}

/// What came of asking one Mac.
enum WidgetAnswer<Value: Sendable>: Sendable {
    case value(Value)
    /// It no longer accepts this iPhone.
    case refused
    case silent
}

// MARK: - Sessions

struct SessionsSnapshot: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable, CaseIterable {
        case needsYou, failed, finished, working

        /// The sidebar's words.
        var words: String {
            switch self {
            case .needsYou: "Needs you"
            case .failed: "Failed"
            case .finished: "Finished"
            case .working: "Working"
            }
        }
    }

    struct Row: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var project: String
        var kind: String
        var state: State
        var at: Double
    }

    struct Mac: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var at: Date
        var rows: [Row]
        var counts: [String: Int]
    }

    var macs: [Mac]

    /// Enough for the largest widget from each Mac.
    static let mostRows = 12

    static func mac(_ gateway: Gateway, _ list: DiriClient.SessionsResponse, now: Date) -> Mac {
        let names = Dictionary((list.projects ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        let nowMs = now.timeIntervalSince1970 * 1000
        let rows = list.sessions.compactMap { session -> Row? in
            guard !session.isAuxiliaryTerminal, session.settled != true, !session.isArchived, (session.snoozedUntil ?? 0) <= nowMs,
                  let signal = SidebarOutline.signal(session) else { return nil }
            let state: State = switch signal {
            case .attention: .needsYou
            case .failed: .failed
            case .unread: .finished
            case .working: .working
            }
            let folder = (session.cwd as NSString).lastPathComponent, title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return Row(id: session.id, title: title.isEmpty ? folder : title, project: names[session.projectID] ?? folder,
                       kind: session.effectiveKind.id, state: state, at: session.updatedAt)
        }
        return Mac(id: gateway.id, name: list.host.isEmpty ? gateway.name : list.host, at: now, rows: Array(ordered(rows).prefix(mostRows)),
                   counts: Dictionary(grouping: rows, by: \.state.rawValue).mapValues(\.count))
    }

    /// What needs someone first, the newest of each on top.
    static func ordered(_ rows: [Row]) -> [Row] {
        let order = Dictionary(uniqueKeysWithValues: State.allCases.enumerated().map { ($1, $0) })
        return rows.sorted { ($0.state == $1.state) ? ($0.at, $0.id) > ($1.at, $1.id) : order[$0.state]! < order[$1.state]! }
    }
}

struct SessionsContent: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case sessions, unpaired, refused, unreachable }

    var kind: Kind
    var rows: [SessionsSnapshot.Row] = []
    var counts: [SessionsSnapshot.State: Int] = [:]
    /// Set once the answer is old enough to say so.
    var age: String?
    /// Macs whose sessions are missing here.
    var silent: [String] = []

    /// The states there are, what needs someone first.
    private var states: [SessionsSnapshot.State] { SessionsSnapshot.State.allCases.filter { (counts[$0] ?? 0) > 0 } }
    var loudest: SessionsSnapshot.State? { states.first }

    private func count(_ state: SessionsSnapshot.State) -> String {
        let count = counts[state] ?? 0
        return switch state {
        case .needsYou: count == 1 ? "1 needs you" : "\(count) need you"
        case .failed: "\(count) failed"
        case .finished: "\(count) finished"
        case .working: "\(count) working"
        }
    }

    /// "2 need you", or the loudest thing there is.
    var headline: String { loudest.map(count) ?? "Nothing working" }
    /// The sessions the headline counts.
    var headlined: [SessionsSnapshot.Row] { rows.filter { $0.state == loudest } }
    /// "1 finished, 3 working": what the headline leaves out.
    var rest: String? { states.count > 1 ? states.dropFirst().map(count).joined(separator: ", ") : nil }

    /// In place of sessions.
    var plain: String? {
        switch kind {
        case .sessions: rows.isEmpty ? "Nothing working or waiting" : nil
        case .unpaired: "Connect your Mac in diri"
        case .refused: "Your Mac no longer accepts this iPhone. Connect it again in diri."
        case .unreachable: "Can’t reach your Mac"
        }
    }

    /// For the one line above the clock.
    var oneLine: String { kind == .refused ? "Connect your Mac again" : plain ?? headline }

    /// One line under everything.
    var footer: String? {
        if let age { return kind == .unreachable ? "Last seen \(age)" : "As of \(age)" }
        guard kind == .sessions, let first = silent.first else { return nil }
        return silent.count == 1 ? "\(first) isn’t answering" : "\(silent.count) Macs aren’t answering"
    }
}

enum SessionsTimeline {
    struct Moment: Equatable, Sendable { var date: Date; var content: SessionsContent }

    struct Plan: Equatable, Sendable {
        var moments: [Moment]
        var next: Date
        var keep: SessionsSnapshot
    }

    /// How long a Mac that stopped answering still shows its last sessions.
    static let trusted: TimeInterval = 3600

    static func plan(_ gateways: [Gateway], _ answers: [String: WidgetAnswer<SessionsSnapshot.Mac>], last: SessionsSnapshot?, now: Date) -> Plan {
        guard !gateways.isEmpty else {
            return Plan(moments: [Moment(date: now, content: .init(kind: .unpaired))], next: now.addingTimeInterval(6 * 3600), keep: .init(macs: []))
        }
        var here: [SessionsSnapshot.Mac] = [], silent: [String] = [], refused = false, keep: [SessionsSnapshot.Mac] = []
        for gateway in gateways {
            switch answers[gateway.id] ?? .silent {
            case let .value(mac): here.append(mac); keep.append(mac)
            case .refused: refused = true
            case .silent:
                let old = last?.macs.first { $0.id == gateway.id }
                silent.append(old?.name ?? gateway.name)
                if let old { keep.append(old) }
            }
        }
        // iOS allows some 40 to 70 looks a day. The app asks for more itself
        // each time it is closed.
        let busy = here.contains { !$0.rows.isEmpty }
        let next = now.addingTimeInterval(busy ? 20 * 60 : 40 * 60)
        guard !here.isEmpty else {
            if silent.isEmpty, refused { return Plan(moments: [Moment(date: now, content: .init(kind: .refused))], next: next, keep: .init(macs: [])) }
            return Plan(moments: old(keep, now: now), next: next, keep: .init(macs: keep))
        }
        let content = joined(here, silent: silent)
        var moments = [Moment(date: now, content: content)]
        for date in WidgetClock.moments(from: now, after: now) {
            var later = content
            later.age = WidgetClock.ago(now, now: date)
            if date.timeIntervalSince(now) >= WidgetClock.useless { later = .init(kind: .unreachable, age: later.age) }
            moments.append(Moment(date: date, content: later))
        }
        return Plan(moments: moments, next: next, keep: .init(macs: keep))
    }

    /// No Mac answered: the last sessions for a while, always with their age,
    /// then only that it can't be reached.
    private static func old(_ macs: [SessionsSnapshot.Mac], now: Date) -> [Moment] {
        guard let at = macs.map(\.at).max() else { return [Moment(date: now, content: .init(kind: .unreachable))] }
        let macs = macs.filter { at.timeIntervalSince($0.at) < 60 } // from the same look
        let last = at.addingTimeInterval(trusted)
        return ([now] + WidgetClock.moments(from: at, after: now)).map { date in
            var content = date < last ? joined(macs, silent: []) : SessionsContent(kind: .unreachable)
            content.age = WidgetClock.ago(at, now: date)
            return Moment(date: date, content: content)
        }
    }

    private static func joined(_ macs: [SessionsSnapshot.Mac], silent: [String]) -> SessionsContent {
        var counts: [SessionsSnapshot.State: Int] = [:]
        for mac in macs { for (state, count) in mac.counts { SessionsSnapshot.State(rawValue: state).map { counts[$0, default: 0] += count } } }
        return SessionsContent(kind: .sessions, rows: SessionsSnapshot.ordered(macs.flatMap(\.rows)), counts: counts, silent: silent)
    }
}

// MARK: - Usage

struct UsageSnapshot: Codable, Equatable, Sendable {
    struct Day: Codable, Equatable, Sendable { var at: Double; var cost: Double; var tokens: Int64; var unpriced: Int64 }

    var gateway: String
    var at: Date
    var cost: Double
    var unpriced: Int64
    var tokens: Int64
    var turns: Int
    var days: [Day]

    init(_ summary: DiriClient.UsageSummary, gateway: String, now: Date) {
        (self.gateway, at) = (gateway, now)
        (cost, unpriced) = (summary.today.costUsd, summary.today.unpricedTokens ?? 0)
        (tokens, turns) = (summary.today.totalTokens, summary.today.turns)
        days = summary.days.map { Day(at: $0.dayUnix, cost: $0.costUsd, tokens: $0.tokens, unpriced: $0.unpricedTokens ?? 0) }
    }
}

struct UsageContent: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case usage(UsageSnapshot), unpaired, refused, unreachable, tooOld }

    var kind: Kind
    /// The day the first number is of.
    var day = "Today"
    var age: String?

    var plain: String? {
        switch kind {
        case .usage: nil
        case .unpaired: "Connect your Mac in diri"
        case .refused: "Your Mac no longer accepts this iPhone. Connect it again in diri."
        case .unreachable: "Can’t reach your Mac"
        case .tooOld: "Update diri on your Mac to see usage"
        }
    }

    var footer: String? {
        age.map { if case .usage = kind { "As of \($0)" } else { "Last seen \($0)" } }
    }
}

enum UsageTimeline {
    struct Moment: Equatable, Sendable { var date: Date; var content: UsageContent }
    struct Plan: Equatable, Sendable { var moments: [Moment]; var next: Date; var keep: UsageSnapshot? }

    /// Spend moves slowly, so an hour old is still today's.
    static let fresh: TimeInterval = 90 * 60

    static func plan(_ gateways: [Gateway], _ answer: UsageContent.Kind, last: UsageSnapshot?, now: Date, calendar: Calendar = .current) -> Plan {
        // A new day starts at nothing, whatever the hour of the last look.
        let midnight = calendar.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime) ?? now.addingTimeInterval(86400)
        let next = min(now.addingTimeInterval(3600), midnight.addingTimeInterval(120))
        let last = last.flatMap { last in gateways.contains { $0.id == last.gateway } ? last : nil }
        switch answer {
        case let .usage(snapshot): return Plan(moments: aging(snapshot, now: now, midnight: midnight, answered: true, calendar), next: next, keep: snapshot)
        case .unreachable:
            guard let last else { return Plan(moments: [Moment(date: now, content: .init(kind: .unreachable))], next: next, keep: nil) }
            return Plan(moments: aging(last, now: now, midnight: midnight, answered: false, calendar), next: next, keep: last)
        case .unpaired, .refused, .tooOld:
            return Plan(moments: [Moment(date: now, content: .init(kind: answer))], next: now.addingTimeInterval(6 * 3600), keep: nil)
        }
    }

    private static func aging(_ snapshot: UsageSnapshot, now: Date, midnight: Date, answered: Bool, _ calendar: Calendar) -> [Moment] {
        let dates = ([now, midnight] + WidgetClock.moments(from: snapshot.at, after: now)).sorted()
        return dates.map { date in
            let old = date.timeIntervalSince(snapshot.at), age = WidgetClock.ago(snapshot.at, now: date)
            guard old < WidgetClock.useless else { return Moment(date: date, content: .init(kind: .unreachable, age: age)) }
            return Moment(date: date, content: .init(kind: .usage(snapshot), day: calendar.isDate(snapshot.at, inSameDayAs: date) ? "Today" : "Yesterday",
                                                    age: old >= fresh || !answered ? age : nil))
        }
    }
}

// MARK: - Asking

enum WidgetFetch {
    /// A widget has some 30 seconds in all.
    static func configuration(_ seconds: TimeInterval) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = seconds
        configuration.timeoutIntervalForResource = seconds
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    static func sessions(_ gateways: [Gateway], now: Date = .now, transport: URLSessionConfiguration? = nil) async -> [String: WidgetAnswer<SessionsSnapshot.Mac>] {
        await withTaskGroup(of: (String, WidgetAnswer<SessionsSnapshot.Mac>).self) { group in
            for gateway in gateways {
                group.addTask {
                    let client = DiriClient(endpoint: gateway.endpoint, configuration: transport ?? configuration(12))
                    do {
                        // Only the rows are kept: a widget has 30 MB, and a
                        // Mac can list a thousand sessions.
                        return (gateway.id, .value(SessionsSnapshot.mac(gateway, try await client.sessions(), now: now)))
                    } catch DiriClient.Failure.unauthorized {
                        return (gateway.id, .refused)
                    } catch {
                        return (gateway.id, .silent)
                    }
                }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
    }

    /// From the first Mac that answers, as the app's own page.
    static func usage(_ gateways: [Gateway], now: Date = .now, transport: URLSessionConfiguration? = nil) async -> UsageContent.Kind {
        guard !gateways.isEmpty else { return .unpaired }
        let answers = await GatewayProbe.probeAll(gateways, timeout: .seconds(4)) { gateway in
            do {
                return .reachable(host: try await DiriClient(endpoint: gateway.endpoint, configuration: transport ?? DiriClient.probeConfiguration()).health().host)
            } catch DiriClient.Failure.unauthorized {
                return .unauthorized
            } catch {
                return .unreachable("")
            }
        }
        guard let live = GatewayProbe.live(gateways, outcomes: answers) else {
            return answers.values.contains(.unauthorized) && !answers.values.contains(.unreachable("")) ? .refused : .unreachable
        }
        do {
            let summary = try await DiriClient(endpoint: live.endpoint, configuration: transport ?? configuration(20)).usage()
            return .usage(UsageSnapshot(summary, gateway: live.id, now: now))
        } catch DiriClient.Failure.http(404, _) {
            return .tooOld
        } catch {
            return .unreachable
        }
    }
}

/// The last answers, in the widgets' own container.
struct WidgetMemory: Sendable {
    let folder: URL

    static let own = WidgetMemory(folder: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])

    func read<Value: Decodable>(_ type: Value.Type, _ name: String) -> Value? {
        (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    func write(_ value: (some Encodable)?, _ name: String) {
        let url = folder.appendingPathComponent(name)
        guard let value, let data = try? JSONEncoder().encode(value) else { try? FileManager.default.removeItem(at: url); return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
