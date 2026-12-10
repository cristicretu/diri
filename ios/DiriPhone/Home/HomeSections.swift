import Foundation

/// The home list, in the order a person away from their desk needs it.
enum HomeSection: String, CaseIterable, Identifiable {
    case needsYou = "Needs you"
    case finished = "Finished"
    case working = "Working"
    case earlier = "Earlier"

    var id: String { rawValue }

    struct Content: Equatable {
        var section: HomeSection
        var sessions: [SessionRecord]
    }

    static func build(_ sessions: [SessionRecord], project: String? = nil) -> [Content] {
        var buckets: [HomeSection: [SessionRecord]] = [:]
        let ids = Set(sessions.map(\.id))
        for session in sessions where !session.isArchived && session.settled != true {
            if let project, session.projectID != project { continue }
            let section = section(of: session)
            // An agent another chat started is that chat's business until it
            // needs a person.
            if section != .needsYou, let parent = session.parent, ids.contains(parent) { continue }
            buckets[section, default: []].append(session)
        }
        return allCases.compactMap { section in
            guard var list = buckets[section] else { return nil }
            if section == .needsYou {
                // Whoever has waited longest is first.
                list.sort { waitingSince($0) < waitingSince($1) }
            } else {
                list.sort { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
            }
            return Content(section: section, sessions: list)
        }
    }

    static func section(of session: SessionRecord) -> HomeSection {
        switch session.attention {
        case .needsInput: .needsYou
        case .doneUnseen: session.kind.id == "shell" || session.isNote ? .earlier : .finished
        case .working: session.kind.id == "shell" ? .earlier : .working
        case .idleSeen, .none: .earlier
        }
    }

    private static func waitingSince(_ session: SessionRecord) -> Double {
        session.needsInput?.occurredAt ?? session.updatedAt
    }
}

enum ShortAge {
    /// "now", "4m", "3h", "Tue", "12 Nov".
    static func text(_ millis: Double, now: Date = .now, calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: millis / 1000)
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h" }
        let format: Date.FormatStyle = seconds < 6 * 86400 ? .dateTime.weekday(.abbreviated) : .dateTime.day().month(.abbreviated)
        return date.formatted(format)
    }

    /// "48s", "6m", "1h 12m".
    static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m" }
        return "\(total / 3600)h \(total % 3600 / 60)m"
    }
}
