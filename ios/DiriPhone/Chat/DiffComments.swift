import Foundation

/// A comment on lines of a session's changes, waiting with the message being
/// written.
struct DiffComment: Codable, Equatable, Identifiable, Sendable {
    /// Which file the numbers count: the one before the change or the one after.
    enum Side: String, Codable, Sendable { case old, new }

    var id = UUID()
    var path: String
    var side: Side
    var first: Int
    var last: Int
    /// The lines it is about, each behind its "+", "-" or " ".
    var lines: [String]
    /// The lines around them on that side, to find them again.
    var before: String?
    var after: String?
    var text: String
    /// What the lines were compared with, in the Mac's words.
    var scope: String?

    /// "client.ts, lines 12–14".
    var place: String { (path as NSString).lastPathComponent + ", " + span }

    var span: String {
        let what = (side == .old ? "removed " : "") + (first == last ? "line" : "lines")
        return first == last ? "\(what) \(first)" : "\(what) \(first)–\(last)"
    }
}

/// Comments as the Mac sends them (`diff_comments.odin`).
///
///     Review comments on the diff (Uncommitted, vs HEAD):
///
///     src/client.ts:12-14
///     > +export const tries = 3
///     Why three?
enum DiffComments {
    /// The Mac quotes six lines: the place is the reference, the quote only orients.
    private static let quoted = 6
    /// Kept of a comment's lines, and of one line, in bytes. A minified file is one long line.
    private static let mostLines = 60, longestLine = 400
    private static let title = "Review comments on the diff"

    // MARK: - Sending

    /// What the agent reads, or nothing.
    static func compose(_ comments: [DiffComment]) -> String {
        let written = comments.filter { !$0.text.allSatisfy(\.isWhitespace) }
        guard let last = written.last else { return "" }
        let blocks = written.map { comment in
            let numbers = comment.first == comment.last ? "\(comment.first)" : "\(comment.first)-\(comment.last)"
            var block = ["\(comment.path):\(numbers)\(comment.side == .old ? " (old)" : "")"]
            block += comment.lines.prefix(quoted).map { "> " + $0 }
            if comment.lines.count > quoted { block.append("> …") }
            block.append(comment.text.trimmingCharacters(in: .whitespacesAndNewlines))
            return block.joined(separator: "\n")
        }
        return (["\(title) (\(last.scope ?? "Uncommitted, vs HEAD")):"] + blocks).joined(separator: "\n\n")
    }

    /// A message with its comments, as the Mac puts them: after what is typed.
    static func compose(_ words: String, _ comments: [DiffComment]) -> String {
        [words, compose(comments)].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// A message without its comments, and those as they were sent.
    static func split(_ message: String) -> (words: String, block: String) {
        var from = message.startIndex, start: String.Index?
        while let found = message.range(of: title, range: from ..< message.endIndex) {
            from = found.upperBound
            guard found.lowerBound == message.startIndex || message[..<found.lowerBound].hasSuffix("\n\n") else { continue }
            let line = message[found.upperBound...].prefix { $0 != "\n" }
            guard line == ":" || (line.hasPrefix(" (") && line.hasSuffix("):")), message[line.endIndex...].hasPrefix("\n\n") else { continue }
            start = found.lowerBound
        }
        guard let start else { return (message, "") }
        return (message[..<start].trimmingCharacters(in: .newlines), String(message[start...]))
    }

    /// As many of the first comments as fit beside `words` in `room` bytes.
    static func fitting(_ comments: [DiffComment], beside words: String, in room: Int) -> [DiffComment] {
        var some = comments
        while !some.isEmpty, compose(words, some).utf8.count > room { some.removeLast() }
        return some
    }

    // MARK: - Lines

    static func clip(_ line: String) -> String {
        guard line.utf8.count > longestLine else { return line }
        return String(decoding: line.utf8.prefix(longestLine), as: UTF8.self).replacingOccurrences(of: "\u{FFFD}", with: "") + "…"
    }

    /// A comment on `rows` of a file's changes. As on the Mac, it is about the
    /// new file unless the last line is one that was removed.
    static func make(on rows: ClosedRange<Int>, of lines: [DiffLine], in path: String) -> DiffComment? {
        guard rows.upperBound < lines.count else { return nil }
        let picked = lines[rows].filter { $0.kind != .gap }
        guard let end = picked.last else { return nil }
        let side: DiffComment.Side = end.kind == .removed ? .old : .new
        let numbers = picked.compactMap { $0.number(on: side) }
        guard let first = numbers.first, let last = numbers.last else { return nil }
        let there = Shown(lines, side)
        return DiffComment(
            path: path, side: side, first: first, last: last,
            lines: picked.prefix(mostLines).map { clip($0.signed) },
            before: there.text(first - 1).map(clip), after: there.text(last + 1).map(clip), text: ""
        )
    }

    /// The lines of one side that a diff shows, by their numbers.
    private struct Shown {
        let side: DiffComment.Side
        let numbers: [Int]
        let rows: [Int: (row: Int, text: String)]

        init(_ lines: [DiffLine], _ side: DiffComment.Side) {
            self.side = side
            var numbers: [Int] = [], rows: [Int: (Int, String)] = [:]
            for (row, line) in lines.enumerated() {
                guard let number = line.number(on: side) else { continue }
                numbers.append(number)
                rows[number] = (row, line.text)
            }
            (self.numbers, self.rows) = (numbers, rows)
        }

        func text(_ number: Int) -> String? { rows[number]?.text }
    }

    /// The comment where its lines are now, with the row to show it under. The
    /// file can have changed since: then the same lines are looked for, and
    /// what stands around them decides between several. Nil when they are gone.
    static func find(_ comment: DiffComment, in lines: [DiffLine]) -> (comment: DiffComment, row: Int)? {
        let shown = Shown(lines, comment.side), skip: Character = comment.side == .old ? "+" : "-"
        let wanted = comment.lines.filter { $0.first != skip }.map { String($0.dropFirst()) }
        guard let head = wanted.first else { return nil }
        let length = comment.last - comment.first
        func fits(_ first: Int) -> Bool {
            guard shown.rows[first + length] != nil else { return false }
            return wanted.indices.allSatisfy { shown.text(first + $0).map(clip) == wanted[$0] }
        }
        func score(_ first: Int) -> Int {
            func same(_ kept: String?, _ number: Int) -> Int { kept != nil && kept == shown.text(number).map(clip) ? 1 : 0 }
            return same(comment.before, first - 1) + same(comment.after, first + length + 1)
        }
        let places = shown.numbers.filter { shown.text($0).map(clip) == head && fits($0) }.map { (first: $0, score: score($0)) }
        guard let best = places.map(\.score).max() else { return nil }
        let equal = places.filter { $0.score == best }
        guard let place = equal.first(where: { $0.first == comment.first }) ?? (equal.count == 1 ? equal[0] : nil),
              let row = shown.rows[place.first + length]?.row else { return nil }
        var moved = comment
        (moved.first, moved.last) = (place.first, place.first + length)
        return (moved, row)
    }
}

extension DiffLine {
    func number(on side: DiffComment.Side) -> Int? { side == .old ? old : new }

    var signed: String {
        switch kind {
        case .added: "+" + text
        case .removed: "-" + text
        case .context, .gap: " " + text
        }
    }
}
