import Foundation

/// Web links in terminal lines. A long one runs over several rows: the
/// terminal breaks it at the last column, and a program that draws its own
/// screen breaks it a little earlier.
enum TerminalLinks {
    struct Found: Equatable {
        var url: URL
        /// The cells it covers, by line index.
        var cells: [Int: Range<Int>]
    }

    /// Links that start or continue in `rows`.
    static func find(in rows: Range<Int>, cols: Int, line: (Int) -> TermLine?) -> [Found] {
        var found: [Found] = []
        var row = rows.lowerBound
        /// Where on the next row the last link ended.
        var resume = 0
        while row < rows.upperBound {
            guard let text = line(row)?.wholeText, text.count > resume else { row += 1; resume = 0; continue }
            let characters = Array(text)
            guard let start = nextStart(in: characters, from: resume) else { row += 1; resume = 0; continue }
            var end = start
            while end < characters.count, isPart(characters[end]) { end += 1 }
            var words = String(characters[start ..< end])
            var spans = [(row, start, end)]
            var last = row, lastEnd = end, lastCount = characters.count, lastCharacters = characters
            var byTerminal = false // then a row that does not carry on is its end
            while lastEnd == lastCount, last + 1 < rows.upperBound, !byTerminal || line(last)?.wrapped == true, let next = line(last + 1).map({ Array($0.wholeText) }),
                  let span = continuation(of: lastCharacters, wrapped: line(last)?.wrapped == true, by: next, cols: cols) {
                byTerminal = byTerminal || line(last)?.wrapped == true
                words += String(next[span])
                last += 1
                spans.append((last, span.lowerBound, span.upperBound))
                (lastEnd, lastCount, lastCharacters) = (span.upperBound, next.count, next)
            }
            let trimmed = trim(words)
            if let url = URL(string: trimmed), url.host?.isEmpty == false {
                var extra = words.count - trimmed.count
                var cells: [Int: Range<Int>] = [:]
                for (index, from, to) in spans.reversed() {
                    let cut = min(extra, to - from)
                    extra -= cut
                    guard to - cut > from, let text = line(index).map({ Array($0.wholeText) }) else { continue }
                    let left = CellWidth.of(String(text[..<from]))
                    cells[index] = left ..< left + CellWidth.of(String(text[from ..< to - cut]))
                }
                found.append(Found(url: url, cells: cells))
            }
            row = last
            resume = lastEnd
        }
        return found
    }

    private static let longest = 40

    /// The link under a cell.
    static func link(line index: Int, column: Int, total: Int, cols: Int, line: (Int) -> TermLine?) -> URL? {
        let rows = max(0, index - longest) ..< min(total, index + longest)
        return find(in: rows, cols: cols, line: line).first { $0.cells[index]?.contains(column) == true }?.url
    }

    private static func nextStart(in text: [Character], from: Int) -> Int? {
        for i in from ..< text.count where text[i] == "h" {
            for scheme in ["https://", "http://"] where text[i...].starts(with: scheme) {
                if i + scheme.count < text.count, isPart(text[i + scheme.count]) { return i }
            }
        }
        return nil
    }

    /// The part of `next` that goes on with a link that reached the end of `row`.
    private static func continuation(of row: [Character], wrapped: Bool, by next: [Character], cols: Int) -> Range<Int>? {
        let indent = next.prefix { $0 == " " }.count
        var end = indent
        while end < next.count, isPart(next[end]) { end += 1 }
        guard end > indent else { return nil }
        if wrapped { return indent == 0 ? 0 ..< end : nil } // broken by the terminal
        guard nextStart(in: next, from: indent) != indent else { return nil }
        // Broken by the program: nearly full, and nothing else on the next row.
        if CellWidth.of(String(row)) >= cols - 6, indent <= 4, end == next.count { return indent ..< end }
        return nil
    }

    private static let parts = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%")
    private static func isPart(_ character: Character) -> Bool { parts.contains(character) }

    /// Without the sentence around it: a full stop, a closing bracket or quote.
    private static func trim(_ words: String) -> String {
        var words = words
        while let last = words.last {
            if ".,;:!?'".contains(last) { words.removeLast(); continue }
            if last == ")", words.filter({ $0 == ")" }).count > words.filter({ $0 == "(" }).count { words.removeLast(); continue }
            if last == "]", words.filter({ $0 == "]" }).count > words.filter({ $0 == "[" }).count { words.removeLast(); continue }
            break
        }
        return words
    }

    /// Lines as text to select from, a line the terminal broke put back together.
    static func text(of rows: Range<Int>, line: (Int) -> TermLine?) -> String {
        var result = ""
        var joins = true
        for index in rows {
            guard let row = line(index) else { continue }
            let text = row.wholeText
            if !joins { result += "\n" }
            // A wide character that did not fit leaves a blank at the edge.
            else if result.last == " ", let first = text.first, CellWidth.of(first) == 2 { result.removeLast() }
            result += text
            joins = row.wrapped
        }
        while result.last?.isWhitespace == true { result.removeLast() }
        return result
    }
}
