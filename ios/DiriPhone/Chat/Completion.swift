import Foundation

/// The "/command", ":skill" or "@mention" being typed at the cursor. The same
/// rules as the Mac's composer (`slash_menu.odin`, `skill_expand.odin`,
/// `agent_mentions.odin`): a command or a skill starts the message or follows a
/// space, so a path, a link or a time is never one. A mention may follow a
/// bracket or a comma too, but no letter, so an address is never one.
struct CompletionTrigger: Equatable, Sendable {
    enum Kind: Sendable {
        /// Runs in the agent: choosing it finishes its name.
        case command
        /// Becomes its own instructions, in place.
        case skill
        /// A file, a folder or an agent: choosing it finishes its name.
        case mention

        var mark: String {
            switch self {
            case .command: "/"
            case .skill: ":"
            case .mention: "@"
            }
        }
    }

    var kind: Kind
    /// What is typed after the mark, up to the cursor.
    var query: String
    /// The whole word, mark included, past the cursor too: what a choice
    /// replaces. In UTF-16, as text views count.
    var range: NSRange

    static func at(_ cursor: Int, in text: String) -> CompletionTrigger? {
        // A plugin's commands are named "plugin:command", so "/" comes first.
        at(cursor, in: text as NSString, .command) ?? at(cursor, in: text as NSString, .skill) ?? at(cursor, in: text as NSString, .mention)
    }

    private static func at(_ cursor: Int, in text: NSString, _ kind: Kind) -> CompletionTrigger? {
        guard cursor > 0, cursor <= text.length else { return nil }
        var start = cursor
        while start > 0, isName(text.character(at: start - 1), kind) { start -= 1 }
        guard start > 0, text.character(at: start - 1) == kind.mark.utf16.first else { return nil }
        let query = text.substring(with: NSRange(location: start, length: cursor - start))
        start -= 1
        guard start == 0 || canPrecede(text.character(at: start - 1), kind) else { return nil }
        var end = cursor
        while end < text.length, isName(text.character(at: end), kind) { end += 1 }
        return .init(kind: kind, query: query, range: NSRange(location: start, length: end - start))
    }

    private static func isName(_ unit: unichar, _ kind: Kind) -> Bool {
        switch unit {
        case 0x30 ... 0x39, 0x41 ... 0x5A, 0x61 ... 0x7A, 0x2D, 0x2E, 0x5F: true // 0-9 A-Z a-z - . _
        case 0x3A: kind == .command // :
        case 0x2F: kind == .mention // /
        default: false
        }
    }

    private static func canPrecede(_ unit: unichar, _ kind: Kind) -> Bool {
        isSpace(unit) || kind == .mention && "([{\"':,;!?>/".utf16.contains(unit)
    }

    private static func isSpace(_ unit: unichar) -> Bool {
        unit <= 0x20 || Unicode.Scalar(unit).map(CharacterSet.whitespacesAndNewlines.contains) == true
    }

    // MARK: - Choosing

    /// A change to the message, and where the cursor goes after it.
    struct Edit: Equatable, Sendable {
        var range: NSRange
        var text: String
        var cursor: Int
    }

    /// "/name" and one space, typed or already there, with the cursor after it.
    func completing(_ name: String, in text: String) -> Edit {
        let next = NSMaxRange(range), whole = text as NSString
        let spaced = next < whole.length && Self.isSpace(whole.character(at: next))
        let word = kind.mark + name
        return Edit(range: range, text: spaced ? word : word + " ", cursor: range.location + word.utf16.count + 1)
    }

    /// The skill's instructions, with the cursor right after them.
    func expanding(_ body: String) -> Edit {
        Edit(range: range, text: body, cursor: range.location + body.utf16.count)
    }
}

/// One row of the list over the message field.
struct CompletionItem: Equatable, Sendable {
    var kind: CompletionTrigger.Kind
    var name: String
    var hint: String?
    var detail: String
    /// Shown instead of the name: a path is long.
    var label: String?
    var icon: Icon?

    enum Icon: Equatable, Sendable { case file, folder, agent(String) }

    var title: String { label ?? kind.mark + name }

    /// What fits `trigger`, best first.
    static func matching(_ trigger: CompletionTrigger, in list: DiriClient.SkillList) -> [CompletionItem] {
        let all: [CompletionItem] = switch trigger.kind {
        case .command:
            // A question on the side is the whole message.
            list.commands.filter { $0.name != SideChat.command || trigger.range.location == 0 }.map { .init(kind: .command, name: $0.name, hint: $0.argumentHint.flatMap { $0.isEmpty ? nil : $0 }, detail: $0.description) }
        case .skill:
            list.skills.map { .init(kind: .skill, name: $0.name, hint: nil, detail: $0.description) }
        case .mention: [] // the Mac looks for those (`MentionFinder`)
        }
        guard !trigger.query.isEmpty else { return all }
        return all.enumerated()
            .compactMap { index, item in item.score(trigger.query).map { (index, item, $0) } }
            .sorted { $0.2 != $1.2 ? $0.2 > $1.2 : $0.0 < $1.0 }
            .map(\.1)
    }

    /// Names before descriptions, and descriptions only from two letters on.
    private func score(_ query: String) -> Int? {
        if let score = CompletionMatch.score(query, in: name) { return 1000 + score }
        return query.utf8.count >= 2 ? CompletionMatch.score(query, in: detail, scattered: false) : nil
    }
}

/// The Mac's palette match (`folder_fuzzy`), so both list the same things in
/// the same order.
enum CompletionMatch {
    static func score(_ query: String, in text: String, scattered: Bool = true) -> Int? {
        let q = query.utf8.map(lower), raw = Array(text.utf8), s = raw.map(lower)
        guard !q.isEmpty else { return 0 }
        guard q.count <= s.count else { return nil }

        var best: Int?, bestStartsWord = false
        for i in 0 ... s.count - q.count where s[i] == q[0] && s[i ..< i + q.count].elementsEqual(q) {
            let starts = startsWord(raw, i)
            if best == nil || starts { (best, bestStartsWord) = (i, starts) }
            if starts { break }
        }
        if let best {
            var score = 100 + q.count * 4
            if best == 0 { score += 60 } else if bestStartsWord { score += 35 }
            if q.count == s.count { score += 80 }
            return score - min(s.count - q.count, 40)
        }

        guard scattered else { return nil }
        var score = 0, next = 0, last = -2
        for i in s.indices where next < q.count && s[i] == q[next] {
            score += 4 + (startsWord(raw, i) ? 10 : 0) + (last == i - 1 ? 8 : 0)
            last = i
            next += 1
        }
        guard next == q.count else { return nil }
        return max(score - min((s.count - q.count) / 2, 30), 1)
    }

    private static func lower(_ byte: UInt8) -> UInt8 { (0x41 ... 0x5A).contains(byte) ? byte + 0x20 : byte }

    private static func startsWord(_ s: [UInt8], _ i: Int) -> Bool {
        guard i > 0 else { return true }
        let before = s[i - 1]
        return "/-_.: ".utf8.contains(before) || (0x41 ... 0x5A).contains(s[i]) && (0x61 ... 0x7A).contains(before)
    }
}
