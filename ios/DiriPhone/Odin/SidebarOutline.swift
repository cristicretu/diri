import Foundation

/// The rows of Odin's sidebar, worked out from the session list alone
/// (`sidebar_g.odin`). Drawing and tapping live elsewhere.
enum SidebarOutline {
    struct Row: Hashable {
        enum Trailing: Hashable {
            case needsYou, working, unread, failed
            case age(String)
            case draft
            case pull(PullRequestMark)
        }

        var id: String
        var depth: Int = 0
        var trailing: Trailing
        /// The title is drawn in full ink: something happened here.
        var news: Bool
        var settled = false
        var snoozed = false
        /// The first pinned chat, when chats with no project are listed over it.
        var startsGroup = false
    }

    struct Folder: Hashable {
        /// The loudest thing inside, shown only while it is closed.
        enum Signal: Int, Hashable { case attention, failed, unread, working }
        var id: String
        var name: String
        var open: Bool
        var count: Int
        var signal: Signal?
    }

    enum Item: Hashable {
        case search
        case new
        case folder(Folder)
        case session(Row)
        case more(project: String, hidden: Int)
        case gap
        case snoozed(count: Int, open: Bool)
        case settled(count: Int, open: Bool)
        case moreSettled

        /// What stays the same while the row's contents change.
        var key: String {
            switch self {
            case .search: "search"
            case .new: "new"
            case let .folder(folder): "folder:" + folder.id
            case let .session(row): (row.settled ? "settled:" : row.snoozed ? "snoozed:" : "session:") + row.id
            case let .more(project, _): "more:" + project
            case .gap: "gap"
            case .snoozed: "snoozed"
            case .settled: "settled"
            case .moreSettled: "settled-more"
            }
        }
    }

    struct State {
        var scope: String?
        var closed: Set<String> = []
        /// Projects showing more than the first six.
        var expanded: Set<String> = []
        var snoozedOpen = false
        var settledOpen = false
        var settledShown = 10
        var selected: String?
        var projectOrder: [String] = []
    }

    static let threadsShown = 6

    /// What the Mac calls the project of a chat that has none.
    static let noProject = "none"

    private static func projectID(_ session: SessionRecord) -> String {
        session.projectID.isEmpty ? noProject : session.projectID
    }

    static func build(_ sessions: [SessionRecord], projects: [String: Project], state: State, now: Date = .now) -> [Item] {
        var items: [Item] = [.search, .new]
        let nowMs = now.timeIntervalSince1970 * 1000
        // Places in `sessions`, not copies: a Mac keeps a thousand settled
        // chats, and this runs on every change of any of them.
        var liveAt: [Int] = [], snoozedAt: [Int] = [], settledAt: [Int] = []
        for at in sessions.indices {
            guard !sessions[at].isAuxiliaryTerminal, state.scope == nil || projectID(sessions[at]) == state.scope else { continue }
            // Diri 1.0 archives without a `settled` flag: those rows are settled
            // too, not hidden from both places.
            if sessions[at].settled == true || sessions[at].isArchived {
                settledAt.append(at)
            } else if (sessions[at].snoozedUntil ?? 0) > nowMs {
                snoozedAt.append(at)
            } else {
                liveAt.append(at)
            }
        }
        let snoozed = snoozedAt.map { sessions[$0] }.sorted { ($0.snoozedUntil ?? 0, $0.id) < ($1.snoozedUntil ?? 0, $1.id) }
        let newest = liveAt.map { sessions[$0] }.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }

        let underPinned = helpersOfPinned(newest)
        let unpinned = newest.filter { !$0.pinned && !underPinned.contains($0.id) }
        // Chats with no project have no folder: all of them, over the pinned ones.
        let loose = nested(unpinned.filter { projectID($0) == noProject }, now: now)
        var pinned = nested(newest.filter { $0.pinned || underPinned.contains($0.id) }, now: now)
        if !loose.isEmpty, !pinned.isEmpty { pinned[0].startsGroup = true }
        items += (loose + pinned).map(Item.session)

        var byProject: [String: [SessionRecord]] = [:]
        var found: [String] = []
        for session in unpinned where projectID(session) != noProject {
            if byProject[session.projectID] == nil { found.append(session.projectID) }
            byProject[session.projectID, default: []].append(session)
        }
        let placed = state.projectOrder.filter { byProject[$0] != nil }
        for project in placed + found.filter({ !placed.contains($0) }) {
            let threads = byProject[project] ?? []
            let open = !state.closed.contains(project)
            let name = projects[project]?.displayName ?? (threads[0].cwd as NSString).lastPathComponent
            items.append(.folder(Folder(
                id: project, name: name, open: open, count: threads.count,
                signal: open ? nil : threads.compactMap(signal).min { $0.rawValue < $1.rawValue }
            )))
            guard open else { continue }
            let rows = nested(threads, now: now)
            let all = state.expanded.contains(project)
            // The open chat never disappears behind "Show more".
            let shown = all ? rows : rows.enumerated().filter { $0.offset < threadsShown || $0.element.id == state.selected }.map(\.element)
            items += shown.map(Item.session)
            if rows.count > threadsShown { items.append(.more(project: project, hidden: all ? 0 : rows.count - shown.count)) }
        }

        if !snoozed.isEmpty || !settledAt.isEmpty {
            items.append(.gap)
        }
        if !snoozed.isEmpty {
            items.append(.snoozed(count: snoozed.count, open: state.snoozedOpen))
            if state.snoozedOpen {
                items += snoozed.map { session in
                    let label = snoozeRemaining(session.snoozedUntil ?? 0, now: now)
                    return .session(Row(id: session.id, trailing: .age(label), news: false, snoozed: true))
                }
            }
        }
        if !settledAt.isEmpty {
            items.append(.settled(count: settledAt.count, open: state.settledOpen))
            if state.settledOpen {
                let newest = settledAt
                    .map { (when: sessions[$0].archivedAt ?? sessions[$0].updatedAt, id: sessions[$0].id) }
                    .sorted { ($0.when, $0.id) > ($1.when, $1.id) }
                items += newest.prefix(state.settledShown).map {
                    .session(Row(id: $0.id, trailing: .age(age($0.when, now: now)), news: false, settled: true))
                }
                if settledAt.count > state.settledShown { items.append(.moreSettled) }
            }
        }
        return items
    }

    static func snoozeRemaining(_ untilMillis: Double, now: Date) -> String {
        let seconds = max(0, untilMillis / 1000 - now.timeIntervalSince1970)
        if seconds < 3600 { return "\(max(1, Int(ceil(seconds / 60))))m" }
        if seconds < 86400 { return "\(Int(ceil(seconds / 3600)))h" }
        return "\(Int(ceil(seconds / 86400)))d"
    }

    /// What a pinned chat started in its own project, and what those started: listed with it.
    private static func helpersOfPinned(_ threads: [SessionRecord]) -> Set<String> {
        let byID = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var found: Set<String> = []
        for thread in threads where !thread.pinned {
            var seen: Set<String> = [thread.id]
            var at = thread
            while let id = at.parentID ?? at.parent, seen.insert(id).inserted,
                  let parent = byID[id], projectID(parent) == projectID(thread) {
                if parent.pinned { found.insert(thread.id); break }
                at = parent
            }
        }
        return found
    }

    /// Threads another thread started sit under it, two levels at most.
    private static func nested(_ threads: [SessionRecord], now: Date) -> [Row] {
        let ids = Set(threads.map(\.id))
        var children: [String: [SessionRecord]] = [:]
        var tops: [SessionRecord] = []
        for thread in threads {
            if let parent = thread.parentID ?? thread.parent, parent != thread.id, ids.contains(parent) {
                children[parent, default: []].append(thread)
            } else {
                tops.append(thread)
            }
        }
        var rows: [Row] = []
        var seen: Set<String> = []
        func add(_ thread: SessionRecord, _ depth: Int) {
            guard seen.insert(thread.id).inserted else { return }
            var row = row(thread, now: now)
            row.depth = min(depth, 2)
            rows.append(row)
            for child in children[thread.id] ?? [] { add(child, depth + 1) }
        }
        tops.forEach { add($0, 0) }
        // A loop of parents has no top; its threads are still listed.
        threads.forEach { add($0, 0) }
        return rows
    }

    static func row(_ session: SessionRecord, now: Date) -> Row {
        let signal = signal(session)
        let trailing: Row.Trailing = switch signal {
        case .attention: .needsYou
        case .failed: .failed
        case .unread: .unread
        case .working: .working
        // As on the Mac: its pull request, once the chat has nothing more pressing to say.
        case nil: session.pr.flatMap { $0.state == .closed ? nil : .pull($0) } ?? .age(age(session.updatedAt, now: now))
        }
        return Row(id: session.id, trailing: trailing, news: signal != nil && signal != .working)
    }

    static func signal(_ session: SessionRecord) -> Folder.Signal? {
        if session.attention == .needsInput { return .attention }
        // A shell is always "working" or "done"; neither is news.
        if session.kind.id == AgentKind.shell.id || session.isNote { return nil }
        if session.error != nil, session.attention != .working { return .failed }
        switch session.attention {
        case .doneUnseen: return .unread
        case .working: return .working
        default: return nil
        }
    }

    /// now, 5m, 3h, 2d, 1w.
    static func age(_ millis: Double, now: Date) -> String {
        let seconds = now.timeIntervalSince1970 - millis / 1000
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h" }
        if seconds < 7 * 86400 { return "\(Int(seconds / 86400))d" }
        return "\(Int(seconds / (7 * 86400)))w"
    }

    /// "48s", "12m 34s", "1h 12m".
    static func worked(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return total % 60 == 0 ? "\(total / 60)m" : "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \(total % 3600 / 60)m"
    }
}
