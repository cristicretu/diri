import Foundation

/// Words quoted into a message that is being written.
struct ChatQuote: Codable, Equatable, Identifiable {
    var id = UUID()
    let text: String
}

/// Quotes as the Mac writes them (`composer_quotes.odin`, `inline_images.odin`):
/// each is a Markdown blockquote with a blank line around it. A message's only
/// quote is plain; several, or one beside attachments, are led by a number.
///
///     > [1]
///     > the quoted words
///
///     what was typed
enum Quotes {
    /// The Mac's `CQ_CAP`, `CQ_TEXT_MAX` and `INLINE_QUOTE_MAX`.
    static let most = 8, longest = 2000, highest = 31
    /// What the Mac keeps of a note that denies an approval, in bytes (`phone_api.odin`).
    static let longestNote = 8000

    /// Trimmed, and cut to what a quote may hold. Code left open by the cut is closed.
    static func clip(_ text: String, to longest: Int = longest) -> String {
        let words = lined(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.utf8.count > longest else { return words }
        var room = longest, end = words.startIndex
        while end < words.endIndex {
            room -= words[end].utf8.count
            if room < 0 { break }
            end = words.index(after: end)
        }
        let head = words[..<end]
        let fences = head.split(separator: "\n").count { $0.drop { $0 == " " || $0 == "\t" }.hasPrefix("```") }
        return head + "…" + (fences % 2 == 1 ? "\n```" : "")
    }

    /// One more quote. Nothing to quote changes nothing; one too many and the first goes, as on the Mac.
    static func adding(_ text: String, to quotes: [ChatQuote]) -> [ChatQuote] {
        let words = clip(text)
        guard !words.isEmpty else { return quotes }
        return (quotes + [ChatQuote(text: words)]).suffix(most)
    }

    static func areNumbered(_ count: Int, attachments: Bool) -> Bool { count > 1 || (count == 1 && attachments) }

    /// What the agent reads.
    static func compose(_ quotes: [ChatQuote], _ typed: String, attachments: Bool = false) -> String {
        let numbered = areNumbered(quotes.count, attachments: attachments)
        let blocks = quotes.enumerated().map { index, quote in
            let lines = quote.text.components(separatedBy: "\n").map { $0.isEmpty ? ">" : "> " + $0 }
            return ((numbered ? ["> [\(index + 1)]"] : []) + lines).joined(separator: "\n")
        }
        let words = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return (blocks + (words.isEmpty ? [] : [words])).joined(separator: "\n\n")
    }

    /// What the agent reads with a denied approval. The Mac cuts a long note at
    /// its end, where the typed words are, so the quotes are cut here first,
    /// and left out when the typed words need all the room.
    static func note(_ quotes: [ChatQuote], _ typed: String) -> String {
        var note = compose(quotes, typed), room = longest
        while note.utf8.count > longestNote {
            room -= 50
            guard room > 0 else { return compose([], typed) }
            note = compose(quotes.map { ChatQuote(text: clip($0.text, to: room)) }, typed)
        }
        return note
    }

    // MARK: - Reading a sent message

    enum Part: Hashable {
        case text(String)
        case quote(String, number: Int?)
    }

    /// A message's quotes and the words around them, in order. Only quotes the
    /// Mac draws as quotes are: numbered ones, and any the message starts
    /// with. Another line that starts with ">" stays as it was typed.
    static func parts(_ text: String) -> [Part] {
        guard text.hasPrefix(">") || text.contains("\n>") else { return [.text(text)] }
        let lines = lined(text).components(separatedBy: "\n")
        // Written in several places on the Mac, each starting with its quotes.
        let plain = lines[0].hasPrefix(">") && number(lines, 0) == nil
        var parts: [Part] = [], typed: [String] = [], index = 0
        func flush() {
            let words = typed.joined(separator: "\n")
            if !words.allSatisfy(\.isWhitespace) { parts.append(.text(words.trimmingCharacters(in: .newlines))) }
            typed = []
        }
        while index < lines.count {
            let starts = index == 0 || lines[index - 1].isEmpty
            if number(lines, index) != nil || (plain && starts && lines[index].hasPrefix(">")) {
                flush()
                parts.append(block(lines, &index))
            } else {
                typed.append(lines[index])
                index += 1
            }
        }
        flush()
        return parts
    }

    /// A message as it is written again: the quotes it starts with, exactly as
    /// they were sent, and the rest.
    static func split(_ text: String) -> (quotes: [ChatQuote], lead: String, typed: String) {
        guard text.hasPrefix(">") else { return ([], "", text) }
        let lines = lined(text).components(separatedBy: "\n")
        var quotes: [ChatQuote] = [], index = 0, end = 0
        while index < lines.count, lines[index].hasPrefix(">") {
            if case let .quote(words, _) = block(lines, &index) { quotes.append(ChatQuote(text: words)) }
            end = index
            while index < lines.count, lines[index].allSatisfy(\.isWhitespace) { index += 1 }
        }
        // Blocks would lose some of it: it stays text.
        guard quotes.count <= most, quotes.allSatisfy({ !$0.text.isEmpty && $0.text.utf8.count <= longest + 16 }) else { return ([], "", text) }
        return (quotes, lines[..<end].joined(separator: "\n"), lines[index...].joined(separator: "\n"))
    }

    /// A quote without its Markdown, to show in a few lines.
    static func preview(_ text: String) -> String {
        func words(_ text: AttributedString) -> String { String(text.characters) }
        return MarkdownBlock.parse(text).compactMap { block -> String? in
            switch block {
            case let .heading(_, text), let .paragraph(text), let .quote(text): words(text)
            case let .item(marker, _, text): marker + " " + words(text)
            case let .code(_, code): code
            case let .table(header, rows): ([header] + rows).map { $0.map(words).joined(separator: "  ") }.joined(separator: "\n")
            case let .media(alt, url, _): alt.isEmpty ? (url as NSString).lastPathComponent : alt
            case .rule: nil
            }
        }.joined(separator: "\n")
    }

    /// In Swift "\r\n" is one character, which would hide a line's end.
    private static func lined(_ text: String) -> String { text.replacingOccurrences(of: "\r\n", with: "\n") }

    /// The number of the quote that starts at a line: "> [2]", with more quote under it.
    private static func number(_ lines: [String], _ index: Int) -> Int? {
        let line = lines[index]
        guard line.hasPrefix("> ["), line.hasSuffix("]"), index + 1 < lines.count, lines[index + 1].hasPrefix(">"),
              index == 0 || !lines[index - 1].hasPrefix(">") else { return nil }
        let digits = line.dropFirst(3).dropLast()
        guard (1 ... 2).contains(digits.count), digits.first != "0", digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = Int(digits), number <= highest else { return nil }
        return number
    }

    /// The quote at `index`, which moves past it.
    private static func block(_ lines: [String], _ index: inout Int) -> Part {
        let number = number(lines, index)
        if number != nil { index += 1 }
        var words: [String] = []
        while index < lines.count, lines[index].hasPrefix(">") {
            let line = lines[index].dropFirst()
            words.append(String(line.hasPrefix(" ") ? line.dropFirst() : line))
            index += 1
        }
        return .quote(words.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), number: number)
    }
}
