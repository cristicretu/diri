import Foundation

/// A reply cut into blocks the chat can lay out natively. Half-written
/// Markdown is normal (a reply streams in), so nothing here can fail: an open
/// fence runs to the end and anything unrecognised is a paragraph.
enum MarkdownBlock: Hashable, Sendable {
    case heading(level: Int, AttributedString)
    case paragraph(AttributedString)
    /// `marker` is "•" or the item's number; `depth` counts nesting.
    case item(marker: String, depth: Int, AttributedString)
    case quote(AttributedString)
    case code(language: String?, String)
    case table(header: [AttributedString], rows: [[AttributedString]])
    case rule

    static func parse(_ text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        let lines = text.components(separatedBy: "\n")
        var index = 0

        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(inline(paragraph.joined(separator: "\n"))))
            paragraph = []
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            defer { index += 1 }

            if trimmed.hasPrefix("```") {
                flush()
                let language = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                blocks.append(.code(language: language.isEmpty ? nil : language, code.joined(separator: "\n")))
            } else if trimmed.isEmpty {
                flush()
            } else if let heading = heading(trimmed) {
                flush()
                blocks.append(heading)
            } else if trimmed.count >= 3, Set(trimmed).count == 1, "-*_".contains(trimmed.first!) {
                flush()
                blocks.append(.rule)
            } else if trimmed.hasPrefix(">") {
                flush()
                blocks.append(.quote(inline(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))))
            } else if let item = item(line) {
                flush()
                blocks.append(item)
            } else if trimmed.hasPrefix("|"), index + 1 < lines.count, isTableRule(lines[index + 1]) {
                flush()
                let header = cells(trimmed)
                var rows: [[AttributedString]] = []
                index += 2
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    // The last line of a reply may still be arriving.
                    rows.append(cells(lines[index].trimmingCharacters(in: .whitespaces), tail: index == lines.count - 1))
                    index += 1
                }
                index -= 1
                blocks.append(.table(header: header, rows: rows))
            } else if line.hasPrefix("  "), paragraph.isEmpty, case let .item(marker, depth, body)? = blocks.last {
                // A wrapped list item.
                blocks[blocks.count - 1] = .item(marker: marker, depth: depth, body + AttributedString(" ") + inline(trimmed))
            } else {
                paragraph.append(trimmed)
            }
        }
        flush()
        return blocks
    }

    private static func heading(_ line: String) -> MarkdownBlock? {
        let level = line.prefix { $0 == "#" }.count
        guard (1 ... 6).contains(level), line.dropFirst(level).first == " " else { return nil }
        return .heading(level: level, inline(line.dropFirst(level).trimmingCharacters(in: .whitespaces)))
    }

    private static func item(_ line: String) -> MarkdownBlock? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let body = line.trimmingCharacters(in: .whitespaces)
        if let first = body.first, "-*+".contains(first), body.dropFirst().first == " " {
            var rest = body.dropFirst(2).trimmingCharacters(in: .whitespaces)
            var marker = "•"
            if rest.hasPrefix("[ ] ") { marker = "☐"; rest = String(rest.dropFirst(4)) }
            if rest.lowercased().hasPrefix("[x] ") { marker = "☑"; rest = String(rest.dropFirst(4)) }
            return .item(marker: marker, depth: indent / 2, inline(rest))
        }
        let digits = body.prefix { $0.isNumber }
        let rest = body.dropFirst(digits.count)
        guard !digits.isEmpty, digits.count <= 3, rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return .item(marker: "\(digits).", depth: indent / 3, inline(String(rest.dropFirst(2))))
    }

    private static func isTableRule(_ line: String) -> Bool {
        let body = line.trimmingCharacters(in: .whitespaces)
        return body.hasPrefix("|") && body.contains("-") && body.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ line: String, tail: Bool = false) -> [AttributedString] {
        var body = Substring(line)
        if body.hasPrefix("|") { body = body.dropFirst() }
        let closed = body.hasSuffix("|")
        if closed { body = body.dropLast() }
        let parts = body.split(separator: "|", omittingEmptySubsequences: false)
        return parts.enumerated().map { index, part in
            cell(part.trimmingCharacters(in: .whitespaces), tail: tail && !closed && index == parts.count - 1)
        }
    }

    /// A table cell is one line, so a list or a line break in one is written
    /// as inline HTML: `<ul><li>a</li><li>b</li></ul>`, `<ol start="3">`,
    /// `<br>`, in any case. Those become lines (`CellLevel`, `CellMarker`,
    /// set by Prose.cell); any other tag, and these in code, stay text.
    /// `tail`: the cell ends a reply that may still be arriving, so a tag cut
    /// off at its end is hidden instead of showing as text.
    static func cell(_ text: String, tail: Bool = false) -> AttributedString {
        guard text.contains("<") else { return inline(text) }
        let source = tail ? trimPartialTag(text) : text
        let s = Array(source.utf8)
        enum Piece { case item(level: Int, marker: String?), br, text(String) }
        var pieces: [Piece] = []
        var lists: [(ordered: Bool, next: Int)] = []
        // A list just closed: text after it starts a new line, this many levels in.
        var after: Int?
        var hadSpace = false
        func add(_ bytes: ArraySlice<UInt8>) {
            let raw = String(decoding: bytes, as: UTF8.self)
            let words = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else {
                if !raw.isEmpty { hadSpace = true }
                return
            }
            let leadingSpace = raw.first?.isWhitespace == true
            if let level = after { pieces.append(.item(level: level, marker: nil)) }
            after = nil
            if case let .text(prev)? = pieces.last {
                pieces[pieces.count - 1] = .text(prev + (hadSpace || leadingSpace ? " " : "") + words)
            } else {
                pieces.append(.text(words))
            }
            hadSpace = raw.last?.isWhitespace == true
        }
        var chunk = 0, i = 0
        while i < s.count {
            let byte = s[i]
            if byte == UInt8(ascii: "\\"), i + 1 < s.count {
                i += 2
                continue
            }
            // Code, matched as the inline parser matches it, keeps its tags.
            if byte == UInt8(ascii: "`") {
                var ticks = 0
                while i + ticks < s.count, s[i + ticks] == byte { ticks += 1 }
                var j = i + ticks
                while j < s.count {
                    guard s[j] == byte else { j += 1; continue }
                    var run = 0
                    while j + run < s.count, s[j + run] == byte { run += 1 }
                    if run == ticks { break }
                    j += run
                }
                i = j < s.count ? j + ticks : i + ticks
                continue
            }
            guard byte == UInt8(ascii: "<"), let tag = cellTag(s[i...]) else {
                i += 1
                continue
            }
            add(s[chunk ..< i])
            switch tag.kind {
            case .itemEnd: break
            case .br:
                if let level = after { pieces.append(.item(level: level, marker: nil)) }
                after = nil
                pieces.append(.br)
            case .list:
                lists.append((tag.ordered, tag.start))
            case .listEnd:
                if !lists.isEmpty {
                    lists.removeLast()
                    after = min(lists.count, 3)
                }
            case .item:
                // Past three levels lists share the third; an item outside any list is a bullet.
                let level = min(max(lists.count, 1), 3)
                var marker = "•"
                if !lists.isEmpty, lists[lists.count - 1].ordered {
                    marker = "\(lists[lists.count - 1].next)."
                    lists[lists.count - 1].next += 1
                }
                pieces.append(.item(level: level, marker: marker))
                after = nil
            }
            i += tag.length
            chunk = i
        }
        add(s[chunk...])
        // A break at the end of a cell adds nothing.
        while case .br? = pieces.last { pieces.removeLast() }
        guard chunk > 0 else { return inline(source.trimmingCharacters(in: .whitespaces)) }
        guard pieces.contains(where: { if case .text = $0 { false } else { true } }) else {
            // Only tags that add nothing, like `</li>` or a closing `<br>`.
            return pieces.reduce(into: AttributedString()) { if case let .text(words) = $1 { $0 += inline(words) } }
        }

        // A line per item, or per text before or after a list; a break
        // inside one continues it. An item without text keeps its marker.
        var groups: [(level: Int, marker: String?, body: [Piece])] = []
        for piece in pieces {
            if case let .item(level, marker) = piece {
                groups.append((level, marker, []))
            } else {
                if groups.isEmpty { groups.append((0, nil, [])) }
                groups[groups.count - 1].body.append(piece)
            }
        }
        var result = AttributedString()
        for group in groups where !group.body.isEmpty || group.marker != nil {
            var line = AttributedString()
            for piece in group.body {
                if case let .text(words) = piece { line += inline(words) } else { line += AttributedString("\n") }
            }
            if line.characters.isEmpty { line = AttributedString("\u{200B}") }
            if group.level > 0 { line[CellLevel.self] = group.level }
            let first = line.characters.startIndex
            line[first ..< line.characters.index(after: first)][CellMarker.self] = group.marker ?? ""
            if !result.characters.isEmpty {
                var gap = AttributedString("\n")
                if let level = result.runs.last?[CellLevel.self] { gap[CellLevel.self] = level }
                result += gap
            }
            result += line
        }
        return result
    }

    private enum CellTagKind { case br, list, listEnd, item, itemEnd }

    /// The tag at `s.first == "<"` if it is one a cell reads, its length, and
    /// for `<ol>` the number it starts at.
    private static func cellTag(_ s: ArraySlice<UInt8>) -> (kind: CellTagKind, length: Int, ordered: Bool, start: Int)? {
        guard let gt = s.firstIndex(of: UInt8(ascii: ">")), gt - s.startIndex >= 2,
              !s[(s.startIndex + 1) ..< gt].contains(UInt8(ascii: "<")) else { return nil }
        var body = String(decoding: s[(s.startIndex + 1) ..< gt], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        let closing = body.hasPrefix("/")
        if closing { body = String(body.dropFirst()).trimmingCharacters(in: .whitespaces) }
        let selfClosing = !closing && body.hasSuffix("/")
        if selfClosing { body = String(body.dropLast()).trimmingCharacters(in: .whitespaces) }
        let space = body.firstIndex { $0 == " " || $0 == "\t" }
        let name = (space.map { body[..<$0] } ?? Substring(body)).lowercased()
        let attributes = space.map { body[body.index(after: $0)...] } ?? ""
        let length = gt - s.startIndex + 1
        if name == "br" { return (.br, length, false, 1) }
        if closing && !attributes.isEmpty || selfClosing { return nil }
        switch name {
        case "li": return (closing ? .itemEnd : .item, length, false, 1)
        case "ul": return (closing ? .listEnd : .list, length, false, 1)
        case "ol":
            // `start="3"`, `start=3` or `start='3'`; anything else counts from 1.
            var start = 1
            if let found = attributes.range(of: "start=", options: .caseInsensitive) {
                let digits = attributes[found.upperBound...].drop { $0 == "\"" || $0 == "'" }.prefix { $0.isASCII && $0.isNumber }.prefix(4)
                if let number = Int(digits) { start = number }
            }
            return (closing ? .listEnd : .list, length, true, start)
        default: return nil
        }
    }

    /// Cuts a tag still arriving at the end of a cell: `<`, `<u`, `</li`, `<ol start="2`.
    private static func trimPartialTag(_ text: String) -> String {
        guard let lt = text.lastIndex(of: "<") else { return text }
        let tail = text[lt...].lowercased()
        guard !tail.contains(">") else { return text }
        let partial = ["<br />", "<br/>", "</br>", "<ul>", "<ol>", "<li>", "</ul>", "</ol>", "</li>"].contains { $0.hasPrefix(tail) }
            || ["<br ", "<ul ", "<ol ", "<li "].contains { tail.count > $0.count && tail.hasPrefix($0) }
        return partial ? String(text[..<lt]) : text
    }

    private static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

/// A line of a table cell's list (`MarkdownBlock.cell`): how deep it is nested, 1 to 3.
enum CellLevel: AttributedStringKey {
    typealias Value = Int
    static let name = "diri.cellLevel"
}

/// On the first character of each line a cell's list starts: its bullet or
/// number, or "" for text before or after the list.
enum CellMarker: AttributedStringKey {
    typealias Value = String
    static let name = "diri.cellMarker"
}
