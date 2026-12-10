import SwiftUI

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
                    rows.append(cells(lines[index].trimmingCharacters(in: .whitespaces)))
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

    private static func cells(_ line: String) -> [AttributedString] {
        var body = Substring(line)
        if body.hasPrefix("|") { body = body.dropFirst() }
        if body.hasSuffix("|") { body = body.dropLast() }
        return body.split(separator: "|", omittingEmptySubsequences: false)
            .map { inline($0.trimmingCharacters(in: .whitespaces)) }
    }

    private static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible
        )
        var result = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        for run in result.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                result[run.range].font = .system(.callout, design: .monospaced)
                result[run.range].backgroundColor = Tokens.Ink.surface
            }
            if run.link != nil { result[run.range].underlineStyle = .single }
        }
        return result
    }
}

struct MarkdownView: View {
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                view(block).padding(.top, index == 0 ? 0 : gap(blocks[index - 1], block))
            }
        }
        .foregroundStyle(Tokens.Ink.primary)
        .textSelection(.enabled)
    }

    private func gap(_ above: MarkdownBlock, _ below: MarkdownBlock) -> CGFloat {
        switch (above, below) {
        case (.item, .item): 8
        case (.heading, _): 8
        case (_, .heading): 24
        default: 14
        }
    }

    @ViewBuilder
    private func view(_ block: MarkdownBlock) -> some View {
        switch block {
        case let .heading(level, text):
            Text(text)
                .font(level <= 2 ? .title3.weight(.semibold) : .headline)
                .accessibilityAddTraits(.isHeader)
        case let .paragraph(text):
            prose(text)
        case let .item(marker, depth, text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                    .foregroundStyle(Tokens.Ink.tertiary)
                    .monospacedDigit()
                    .frame(minWidth: 16, alignment: .leading)
                prose(text)
            }
            .padding(.leading, CGFloat(min(depth, 3)) * 20)
        case let .quote(text):
            prose(text)
                .foregroundStyle(Tokens.Ink.secondary)
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Tokens.Ink.hairline.frame(width: 2) }
        case let .code(_, code):
            ScrollView(.horizontal) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .lineSpacing(3)
                    .fixedSize()
                    .padding(14)
            }
            .scrollIndicators(.hidden)
            .background(Tokens.Ink.surface, in: .rect(cornerRadius: 14, style: .continuous))
            .contextMenu { Button("Copy code", systemImage: "doc.on.doc") { UIPasteboard.general.string = code } }
        case let .table(header, rows):
            ScrollView(.horizontal) {
                Grid(alignment: .topLeading, horizontalSpacing: 20, verticalSpacing: 8) {
                    GridRow { ForEach(Array(header.enumerated()), id: \.offset) { Text($1).fontWeight(.semibold) } }
                    Divider()
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { Text($1).frame(maxWidth: 220, alignment: .leading) }
                        }
                    }
                }
                .font(.subheadline)
            }
            .scrollIndicators(.hidden)
        case .rule:
            Tokens.Ink.hairline.frame(height: 1).padding(.vertical, 4)
        }
    }

    private func prose(_ text: AttributedString) -> some View {
        Text(text).font(.body).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    }
}
