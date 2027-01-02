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
        case spaceChat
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
            case .spaceChat: "space-chat"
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
        /// Only what is in the open one of the Mac's spaces.
        var homes: SpaceHomes?
        var spaceChatTitle: String?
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
        // Places in `sessions`, not copies: a Mac can list a thousand chats,
        // and this runs on every change of any of them.
        var live: [Int] = [], snoozed: [Int] = [], settled: [Int] = []
        let places = state.homes?.places(of: sessions)
        for at in sessions.indices {
            if let places, places[at] != state.homes?.open { continue }
            guard !sessions[at].isAuxiliaryTerminal, sessions[at].spaceID != nil || state.scope == nil || projectID(sessions[at]) == state.scope else { continue }
            // Diri 1.0 archives without a `settled` flag: those rows are settled
            // too, not hidden from both places.
            if sessions[at].settled == true || sessions[at].isArchived {
                settled.append(at)
            } else if (sessions[at].snoozedUntil ?? 0) > nowMs {
                snoozed.append(at)
            } else {
                live.append(at)
            }
        }
        let ordered = latestFirst(live, sessions) { $0.updatedAt }
        let direct = ordered.filter { sessions[$0].spaceID != nil }
        let newest = ordered.filter { sessions[$0].spaceID == nil }
        func rows(_ threads: some Sequence<(at: Int, depth: Int)>) -> [Row] {
            threads.map { thread in
                var row = row(sessions[thread.at], now: now)
                row.depth = thread.depth
                return row
            }
        }

        let underPinned = helpersOfPinned(newest, sessions)
        let unpinned = newest.filter { !sessions[$0].pinned && !underPinned.contains($0) }
        // Chats with no project have no folder: all of them, over the pinned ones.
        let loose = rows(nested(unpinned.filter { projectID(sessions[$0]) == noProject }, sessions))
        var pinned = rows(nested(newest.filter { sessions[$0].pinned || underPinned.contains($0) }, sessions))
        if !loose.isEmpty, !pinned.isEmpty { pinned[0].startsGroup = true }

        if let at = direct.first {
            var chat = row(sessions[at], now: now)
            chat.startsGroup = true
            items.append(.session(chat))
            settled.append(contentsOf: direct.dropFirst())
        } else if state.spaceChatTitle != nil {
            items.append(.spaceChat)
        }

        items += (loose + pinned).map(Item.session)
        var byProject: [String: [Int]] = [:]
        var found: [String] = []
        for at in unpinned where projectID(sessions[at]) != noProject {
            if byProject[sessions[at].projectID] == nil { found.append(sessions[at].projectID) }
            byProject[sessions[at].projectID, default: []].append(at)
        }
        let placed = state.projectOrder.filter { byProject[$0] != nil }
        for project in placed + found.filter({ !placed.contains($0) }) {
            let threads = byProject[project] ?? []
            let open = !state.closed.contains(project)
            let name = projects[project]?.displayName ?? (sessions[threads[0]].cwd as NSString).lastPathComponent
            items.append(.folder(Folder(
                id: project, name: name, open: open, count: threads.count,
                signal: open ? nil : threads.compactMap { signal(sessions[$0]) }.min { $0.rawValue < $1.rawValue }
            )))
            guard open else { continue }
            let all = nested(threads, sessions)
            let expanded = state.expanded.contains(project)
            // The open chat never disappears behind "Show more".
            let shown = expanded ? all : all.enumerated().filter { $0.offset < threadsShown || sessions[$0.element.at].id == state.selected }.map(\.element)
            items += rows(shown).map(Item.session)
            if all.count > threadsShown { items.append(.more(project: project, hidden: expanded ? 0 : all.count - shown.count)) }
        }

        if !snoozed.isEmpty || !settled.isEmpty {
            items.append(.gap)
        }
        if !snoozed.isEmpty {
            items.append(.snoozed(count: snoozed.count, open: state.snoozedOpen))
            if state.snoozedOpen {
                let soonest = snoozed.map { (until: sessions[$0].snoozedUntil ?? 0, id: sessions[$0].id) }.sorted { ($0.until, $0.id) < ($1.until, $1.id) }
                items += soonest.map {
                    .session(Row(id: $0.id, trailing: .age(snoozeRemaining($0.until, now: now)), news: false, snoozed: true))
                }
            }
        }
        if !settled.isEmpty {
            items.append(.settled(count: settled.count, open: state.settledOpen))
            if state.settledOpen {
                items += latestFirst(settled, sessions) { $0.archivedAt ?? $0.updatedAt }.prefix(state.settledShown).map { at in
                    let when = sessions[at].archivedAt ?? sessions[at].updatedAt
                    return .session(Row(id: sessions[at].id, trailing: .age(age(when, now: now)), news: false, settled: true))
                }
                if settled.count > state.settledShown { items.append(.moreSettled) }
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

    private static func latestFirst(_ places: [Int], _ sessions: [SessionRecord], by when: (SessionRecord) -> Double) -> [Int] {
        places.map { (when: when(sessions[$0]), id: sessions[$0].id, at: $0) }
            .sorted { ($0.when, $0.id) > ($1.when, $1.id) }.map(\.at)
    }

    private static func parent(_ session: SessionRecord) -> String? { session.parentID ?? session.parent }

    /// What a pinned chat started in its own project, and what those started: listed with it.
    private static func helpersOfPinned(_ threads: [Int], _ sessions: [SessionRecord]) -> Set<Int> {
        guard threads.contains(where: { sessions[$0].pinned }), threads.contains(where: { parent(sessions[$0]) != nil }) else { return [] }
        let byID = Dictionary(threads.map { (sessions[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        var found: Set<Int> = []
        for thread in threads where !sessions[thread].pinned {
            var seen: Set<String> = [sessions[thread].id]
            var at = thread
            while let id = parent(sessions[at]), seen.insert(id).inserted,
                  let above = byID[id], projectID(sessions[above]) == projectID(sessions[thread]) {
                if sessions[above].pinned { found.insert(thread); break }
                at = above
            }
        }
        return found
    }

    /// Threads another thread started sit under it, two levels at most.
    private static func nested(_ threads: [Int], _ sessions: [SessionRecord]) -> [(at: Int, depth: Int)] {
        guard threads.contains(where: { parent(sessions[$0]) != nil }) else { return threads.map { ($0, 0) } }
        let ids = Set(threads.map { sessions[$0].id })
        var children: [String: [Int]] = [:]
        var tops: [Int] = []
        for thread in threads {
            if let parent = parent(sessions[thread]), parent != sessions[thread].id, ids.contains(parent) {
                children[parent, default: []].append(thread)
            } else {
                tops.append(thread)
            }
        }
        var rows: [(at: Int, depth: Int)] = []
        var seen: Set<Int> = []
        func add(_ thread: Int, _ depth: Int) {
            guard seen.insert(thread).inserted else { return }
            rows.append((thread, min(depth, 2)))
            for child in children[sessions[thread].id] ?? [] { add(child, depth + 1) }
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

    /// What each space that is not open has to say, by its place.
    static func calls(_ sessions: [SessionRecord], homes: SpaceHomes, now: Date = .now) -> [Int: Call] {
        let places = homes.places(of: sessions), nowMs = now.timeIntervalSince1970 * 1000
        var found: [Int: Call] = [:]
        for (at, session) in sessions.enumerated() where places[at] != homes.open {
            guard !session.isAuxiliaryTerminal, session.settled != true, !session.isArchived, (session.snoozedUntil ?? 0) <= nowMs else { continue }
            guard let signal = signal(session), signal != .working else { continue }
            let call: Call = signal == .unread ? .finished : .needsYou
            if found[places[at]] != .needsYou { found[places[at]] = call }
        }
        return found
    }

    enum Call { case finished, needsYou }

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
