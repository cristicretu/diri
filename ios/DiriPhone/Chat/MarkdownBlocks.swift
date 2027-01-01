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
    case media(alt: String, url: String, isVideo: Bool)
    case rule

    static func parse(_ text: String) -> [MarkdownBlock] { read(text).blocks }

    /// A reply as it arrives. Every few words the Mac sends all of it again,
    /// and only its end is new: what comes before the last blank line with a
    /// block right after it stays as it was read.
    struct Arriving {
        private var text = "", starts: [Int] = []
        private(set) var blocks: [MarkdownBlock] = []

        mutating func read(_ next: String) -> [MarkdownBlock] {
            if next == text { return blocks }
            var kept = 0
            if next.utf8.starts(with: text.utf8) {
                let lines = text.components(separatedBy: "\n")
                // After a blank line nothing is open: no paragraph, code or table.
                if let start = starts.last(where: { $0 > 0 && lines[$0 - 1].trimmingCharacters(in: .whitespaces).isEmpty }) {
                    kept = starts.firstIndex(of: start) ?? 0
                }
            }
            (blocks, starts) = MarkdownBlock.read(next, after: Array(blocks[..<kept]), Array(starts[..<kept]), at: kept > 0 ? starts[kept] : 0)
            text = next
            return blocks
        }
    }

    /// What a reader would point at as one thing, with the Markdown it was
    /// written in: each block alone, but the lines of a blockquote together.
    static func passages(_ text: String) -> [(blocks: Range<Int>, source: String)] {
        let (blocks, starts) = read(text), lines = text.components(separatedBy: "\n")
        var result: [(blocks: Range<Int>, source: String)] = []
        var index = 0
        while index < blocks.count {
            var end = index + 1
            if case .quote = blocks[index] {
                while end < blocks.count, case .quote = blocks[end], starts[end] == starts[end - 1] + 1 { end += 1 }
            }
            // Pictures on one line start together.
            let next = starts[end...].first { $0 > starts[end - 1] } ?? lines.count
            var source = lines[starts[index] ..< next].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            // Code still arriving has no last fence yet.
            if case .code = blocks[index] {
                let last = source.components(separatedBy: "\n").dropFirst().last?.trimmingCharacters(in: .whitespaces)
                if last?.hasPrefix("```") != true { source += "\n```" }
            }
            result.append((index ..< end, source))
            index = end
        }
        return result
    }

    /// The blocks, and the line each starts on.
    private static func read(_ text: String, after before: [MarkdownBlock] = [], _ begun: [Int] = [], at line: Int = 0) -> (blocks: [MarkdownBlock], starts: [Int]) {
        var blocks = before, starts = begun
        var paragraph: [String] = [], opening = 0
        let lines = text.components(separatedBy: "\n")
        var index = line

        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(inline(paragraph.joined(separator: "\n"))))
            starts.append(opening)
            paragraph = []
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let first = index
            defer {
                while starts.count < blocks.count { starts.append(first) }
                index += 1
            }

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
            } else if let mediaItems = parseMediaLine(trimmed) {
                flush()
                for item in mediaItems {
                    blocks.append(.media(alt: item.alt, url: item.url, isVideo: item.isVideo))
                }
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
                if paragraph.isEmpty { opening = index }
                paragraph.append(trimmed)
            }
        }
        flush()
        return (blocks, starts)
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

    /// Matches one or more `![alt](path)` items on a line (matching desktop `media_paths.odin`):
    /// handles spaces in paths, `<path>`, `"title"`, and balanced parentheses like `shot (2).png`.
    static func parseMediaLine(_ line: String) -> [(alt: String, url: String, isVideo: Bool)]? {
        var rest = Substring(line.trimmingCharacters(in: .whitespaces))
        guard rest.hasPrefix("![") else { return nil }
        var out: [(alt: String, url: String, isVideo: Bool)] = []
        while !rest.isEmpty {
            guard let item = parseMediaAt(rest) else { return nil }
            out.append((item.alt, item.url, isVideoPath(item.url)))
            rest = rest[item.end...].drop { $0 == " " || $0 == "\t" }
        }
        return out.isEmpty ? nil : out
    }

    private static func parseMediaAt(_ s: Substring) -> (alt: String, url: String, end: Substring.Index)? {
        guard s.hasPrefix("![") else { return nil }
        guard let mid = s.range(of: "](") else { return nil }
        let altStart = s.index(s.startIndex, offsetBy: 2)
        guard mid.lowerBound >= altStart else { return nil }
        let from = mid.upperBound
        var depth = 0
        var angle = from < s.endIndex && s[from] == "<"
        var close: Substring.Index?
        var idx = from
        while idx < s.endIndex {
            let c = s[idx]
            if angle {
                if c == ">" { angle = false }
                idx = s.index(after: idx)
                continue
            }
            if c == "(" { depth += 1 }
            else if c == ")" {
                if depth == 0 { close = idx; break }
                depth -= 1
            }
            idx = s.index(after: idx)
        }
        guard let close else { return nil }
        var dest = s[from ..< close].trimmingCharacters(in: .whitespaces)
        if dest.hasPrefix("<"), let gt = dest.firstIndex(of: ">") {
            dest = String(dest[dest.index(after: dest.startIndex) ..< gt])
        } else if dest.count > 2, let last = dest.last, last == "\"" || last == "'" {
            let marker = " \(last)"
            if let titleRange = dest.range(of: marker) {
                dest = dest[..<titleRange.lowerBound].trimmingCharacters(in: .whitespaces)
            }
        }
        guard !dest.isEmpty else { return nil }
        let alt = s[altStart ..< mid.lowerBound].trimmingCharacters(in: .whitespaces)
        return (alt, dest, s.index(after: close))
    }

    static func isVideoPath(_ url: String) -> Bool {
        let base = url.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? url
        let ext = (base as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm", "mkv"].contains(ext)
    }

    private static func inline(_ text: String) -> AttributedString {
        // Rewrite Markdown links pointing to local paths (`[demo](out/demo.mp4)`) into `diri-file:`
        // URLs before Swift's Markdown parser drops relative/non-scheme links.
        let rewritten = FileLinkParser.rewriteLocalMarkdownLinks(in: text)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible
        )
        var parsed = (try? AttributedString(markdown: rewritten, options: options)) ?? AttributedString(text)
        FileLinkParser.linkifyFileReferences(in: &parsed)
        return parsed
    }
}

/// Detects and parses local file links (matching desktop `file_links.odin`) and `localhost` URLs.
enum FileLinkParser {
    static let scheme = "diri-file"

    private static let previewableExtensions: Set<String> = [
        "mp4", "mov", "m4v", "webm", "mkv",
        "mp3", "m4a", "wav", "aac", "ogg", "oga", "opus", "flac", "aif", "aiff", "caf",
        "html", "htm", "pdf",
        "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "avif",
        "md", "markdown", "mdx", "json", "csv", "txt", "log",
        "swift", "odin", "ts", "tsx", "js", "jsx", "py", "rs", "go", "rb", "c", "h", "m", "mm", "cpp", "css", "yml", "yaml", "toml", "sh", "sql",
    ]

    private static let bareNames: Set<String> = [
        "Makefile", "Dockerfile", "Gemfile", "Rakefile", "Procfile", "Justfile", "Podfile", "Brewfile", "CMakeLists.txt",
    ]

    static func fileURL(for reference: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.path = ""
        components.queryItems = [URLQueryItem(name: "ref", value: reference)]
        return components.url
    }

    /// Parses a `diri-file:` URL (or raw path reference like `src/app.swift:42` or `file:///tmp/a.mp4`)
    /// into `(path, optionalLine)`.
    static func parseFileURL(_ url: URL) -> (path: String, line: Int?)? {
        if url.scheme == scheme {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            if let ref = comps?.queryItems?.first(where: { $0.name == "ref" })?.value, !ref.isEmpty {
                return splitLine(ref)
            }
            let raw = url.absoluteString.replacingOccurrences(of: "\(scheme):", with: "")
            let decoded = raw.removingPercentEncoding ?? raw
            guard !decoded.isEmpty else { return nil }
            return splitLine(decoded)
        }
        if url.isFileURL {
            return splitLine(url.path)
        }
        return nil
    }

    /// Parses `http(s)://localhost:<port>/path` so tapping it tunnels through `PreviewController`.
    static func parseLocalhostURL(_ url: URL) -> (port: Int, path: String)? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              ["localhost", "127.0.0.1", "0.0.0.0", "::1"].contains(host)
        else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty { path += "?\(query)" }
        return (port, path)
    }

    static func splitLine(_ raw: String) -> (path: String, line: Int?) {
        var s = trimToken(raw)
        if s.hasPrefix("file://") { s = String(s.dropFirst("file://".count)) }
        if let hash = s.range(of: "#L", options: .backwards) {
            let digits = s[hash.upperBound...].prefix { $0.isNumber }
            if let n = Int(digits), n > 0 {
                return (String(s[..<hash.lowerBound]), n)
            }
        }
        // Peel `:line` or `:line:col` off the end.
        var parts = s.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count >= 2, let last = Int(parts.last ?? ""), last > 0 {
            if parts.count >= 3, let prev = Int(parts[parts.count - 2]), prev > 0 {
                parts.removeLast(2)
                return (parts.joined(separator: ":"), prev)
            }
            parts.removeLast()
            return (parts.joined(separator: ":"), last)
        }
        return (s, nil)
    }

    static func trimToken(_ token: String) -> String {
        var s = token
        let leading = CharacterSet(charactersIn: "([{<'\"`")
        while let first = s.unicodeScalars.first, leading.contains(first) { s.removeFirst() }
        while let last = s.last {
            if ".,;!?`'\"}>]:".contains(last) {
                s.removeLast()
                continue
            }
            if last == ")", s.count(where: { $0 == "(" }) < s.count(where: { $0 == ")" }) {
                s.removeLast()
                continue
            }
            break
        }
        return s
    }

    static func isLocalPathCandidate(_ raw: String, inCode: Bool) -> Bool {
        let s = trimToken(raw)
        guard s.count >= 3, s.count <= 1024 else { return false }
        if s.hasPrefix("http://") || s.hasPrefix("https://") || s.hasPrefix("mailto:") || s.hasPrefix("#") || s.hasPrefix("@") {
            return false
        }
        let (path, line) = splitLine(s)
        guard !path.isEmpty, !path.hasSuffix("/"), !path.contains("://") else { return false }
        let name = (path as NSString).lastPathComponent
        let hasDir = path.contains("/")
        if bareNames.contains(name) { return hasDir || inCode || line != nil }
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, ext.count <= 10, ext.first?.isLetter == true, ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { return false }
        if !hasDir && !inCode && line == nil {
            // In plain prose, allow bare filenames only when clearly a media/HTML/document artifact.
            return ["mp4", "mov", "m4v", "webm", "html", "htm", "pdf", "png", "jpg", "jpeg", "gif", "webp", "svg"].contains(ext)
        }
        // Reject domain-like strings such as `example.com/foo` when not in code and no line number.
        if hasDir && !inCode && line == nil && !path.hasPrefix("/") && !path.hasPrefix("~") && !path.hasPrefix(".") {
            if let first = path.split(separator: "/").first, first.contains(".") { return false }
        }
        return inCode || line != nil || hasDir || previewableExtensions.contains(ext)
    }

    /// Rewrites `[label](local/path.html)` and `[label](file:///tmp/demo.mp4)` into `[label](diri-file:?ref=...)`.
    static func rewriteLocalMarkdownLinks(in text: String) -> String {
        guard text.contains("](") else { return text }
        var out = ""
        var i = text.startIndex
        while i < text.endIndex {
            // Skip inline code spans untouched.
            if text[i] == "`" {
                let start = i
                var ticks = 0
                while i < text.endIndex, text[i] == "`" { ticks += 1; i = text.index(after: i) }
                let closing = String(repeating: "`", count: ticks)
                if let endRange = text[i...].range(of: closing) {
                    out += text[start ..< endRange.upperBound]
                    i = endRange.upperBound
                } else {
                    out += text[start...]
                    break
                }
                continue
            }
            if text[i] == "[", (i == text.startIndex || text[text.index(before: i)] != "!") {
                if let mid = text[i...].range(of: "]("),
                   !text[i ..< mid.lowerBound].contains("\n"),
                   let close = text[mid.upperBound...].firstIndex(of: ")")
                {
                    let dest = String(text[mid.upperBound ..< close]).trimmingCharacters(in: .whitespaces)
                    let unangled = dest.hasPrefix("<") && dest.hasSuffix(">") ? String(dest.dropFirst().dropLast()) : dest
                    if (unangled.hasPrefix("file://") || isLocalPathCandidate(unangled, inCode: true)),
                       let encoded = fileURL(for: unangled)?.absoluteString
                    {
                        out += text[i ..< mid.upperBound]
                        out += encoded
                        out += ")"
                        i = text.index(after: close)
                        continue
                    }
                }
            }
            out.append(text[i])
            i = text.index(after: i)
        }
        return out
    }

    /// Attaches `diri-file:` links to inline code spans and prose tokens naming local files.
    static func linkifyFileReferences(in attributed: inout AttributedString) {
        var edits: [(Range<AttributedString.Index>, URL)] = []
        for run in attributed.runs {
            if run.link != nil { continue }
            let isCode = run.inlinePresentationIntent?.contains(.code) == true
            let slice = String(attributed[run.range].characters)
            if isCode {
                let trimmed = slice.trimmingCharacters(in: .whitespacesAndNewlines)
                if isLocalPathCandidate(trimmed, inCode: true), let url = fileURL(for: trimmed) {
                    edits.append((run.range, url))
                }
            } else {
                // Scan whitespace-delimited tokens in prose.
                var pos = run.range.lowerBound
                let end = run.range.upperBound
                while pos < end {
                    while pos < end, attributed.characters[pos].isWhitespace {
                        pos = attributed.characters.index(after: pos)
                    }
                    let tokenStart = pos
                    while pos < end, !attributed.characters[pos].isWhitespace {
                        pos = attributed.characters.index(after: pos)
                    }
                    guard tokenStart < pos else { continue }
                    let raw = String(attributed[tokenStart ..< pos].characters)
                    let trimmed = trimToken(raw)
                    if isLocalPathCandidate(trimmed, inCode: false), let url = fileURL(for: trimmed) {
                        if let sub = raw.range(of: trimmed) {
                            let leadCount = raw.distance(from: raw.startIndex, to: sub.lowerBound)
                            let len = trimmed.count
                            let linkStart = attributed.characters.index(tokenStart, offsetBy: leadCount)
                            let linkEnd = attributed.characters.index(linkStart, offsetBy: len)
                            edits.append((linkStart ..< linkEnd, url))
                        }
                    }
                }
            }
        }
        for (range, url) in edits {
            attributed[range].link = url
        }
    }

    /// Extracts unique previewable file paths mentioned in raw tool output or subagent reports.
    static func extractOutputFiles(from text: String, limit: Int = 6) -> [String] {
        var found: [String] = []
        var seen: Set<String> = []
        for raw in text.split(whereSeparator: { $0.isWhitespace }) {
            let trimmed = trimToken(String(raw))
            let (path, _) = splitLine(trimmed)
            let ext = (path as NSString).pathExtension.lowercased()
            guard ["mp4", "mov", "m4v", "webm", "html", "htm", "pdf", "png", "jpg", "jpeg", "gif", "webp", "svg"].contains(ext),
                  isLocalPathCandidate(trimmed, inCode: true),
                  !seen.contains(path)
            else { continue }
            seen.insert(path)
            found.append(path)
            if found.count >= limit { break }
        }
        return found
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
