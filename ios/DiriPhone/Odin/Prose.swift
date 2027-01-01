import UIKit

/// A reply's Markdown as Odin sets it. Neighbouring paragraphs, lists and
/// headings share one text view, so a selection can run across them; code and
/// tables get their own.
enum ProsePart: Hashable {
    case text([MarkdownBlock])
    case quote(AttributedString)
    case code(language: String?, String)
    case table(header: [AttributedString], rows: [[AttributedString]])
    case media(alt: String, url: String, isVideo: Bool)
    case rule

    static func split(_ blocks: [MarkdownBlock]) -> [ProsePart] {
        var parts: [ProsePart] = []
        var run: [MarkdownBlock] = []
        func flush() {
            if !run.isEmpty { parts.append(.text(run)) }
            run = []
        }
        for block in blocks {
            switch block {
            case .heading, .paragraph, .item: run.append(block)
            case let .quote(text): flush(); parts.append(.quote(text))
            case let .code(language, code): flush(); parts.append(.code(language: language, code))
            case let .table(header, rows): flush(); parts.append(.table(header: header, rows: rows))
            case let .media(alt, url, isVideo): flush(); parts.append(.media(alt: alt, url: url, isVideo: isVideo))
            case .rule: flush(); parts.append(.rule)
            }
        }
        flush()
        return parts
    }

    /// Two parts of one kind can swap contents without a new view, which is
    /// what keeps a streaming reply still.
    var kind: Int {
        switch self {
        case .text: 0
        case .quote: 1
        case .code: 2
        case .table: 3
        case .rule: 4
        case .media: 5
        }
    }
}

extension NSAttributedString.Key {
    static let codeChip = NSAttributedString.Key("odin.codeChip")
    /// What a list marker or the end of a block is in Markdown.
    static let source = NSAttributedString.Key("odin.source")
    /// Which of the blocks set together a character belongs to.
    static let block = NSAttributedString.Key("odin.block")
    /// A table cell list item's bullet or number, drawn in the gutter before its line.
    static let cellMarker = NSAttributedString.Key("odin.cellMarker")
    /// A table cell's widened gutter width, when numbered markers exceed `Prose.cellGutter`.
    static let cellGutter = NSAttributedString.Key("odin.cellGutter")
}

@MainActor
enum Prose {
    static func string(_ blocks: [MarkdownBlock]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            let last = index == blocks.count - 1
            let gap: CGFloat
            if last { gap = 0 } else if case .item = block, case .item = blocks[index + 1] { gap = 4 } else if case .heading = block { gap = 6 } else { gap = 10 }
            let line: NSMutableAttributedString
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = Odin.pt(gap)
            switch block {
            case let .heading(level, text):
                let size: CGFloat = level == 1 ? 18.5 : level == 2 ? 16 : Odin.body
                line = inline(text, size: size, weight: .semibold, height: size * 1.42, style: style)
                if index > 0 { style.paragraphSpacingBefore = Odin.pt(6) }
            case let .paragraph(text):
                line = inline(text, size: Odin.body, style: style)
            case let .item(marker, depth, text):
                let indent = Odin.pt(20) * CGFloat(min(depth, 3)), hang = indent + Odin.pt(marker.count > 2 ? 24 : 20)
                style.firstLineHeadIndent = indent + (marker == "•" ? Odin.pt(5) : 0)
                style.headIndent = hang
                style.tabStops = [NSTextTab(textAlignment: .left, location: hang)]
                line = inline(text, size: Odin.body, style: style)
                let lead = NSMutableAttributedString(string: marker + "\t", attributes: line.length > 0 ? line.attributes(at: 0, effectiveRange: nil) : [:])
                let all = NSRange(location: 0, length: lead.length)
                lead.removeAttribute(.codeChip, range: all)
                lead.addAttributes([.foregroundColor: Odin.Ink.muted, .font: Odin.font(Odin.body)], range: all)
                lead.removeAttribute(.link, range: all)
                let written = ["•": "-", "☐": "- [ ]", "☑": "- [x]"][marker] ?? marker
                lead.addAttribute(.source, value: String(repeating: "  ", count: depth) + written + " ", range: all)
                line.insert(lead, at: 0)
            default: continue
            }
            if !last { line.append(NSAttributedString(string: "\n", attributes: line.length > 0 ? line.attributes(at: line.length - 1, effectiveRange: nil) : [:])) }
            if let end = line.length > 0 ? NSRange(location: line.length - 1, length: 1) : nil, !last {
                line.removeAttribute(.codeChip, range: end)
                line.addAttribute(.source, value: gap == 4 ? "\n" : "\n\n", range: end)
            }
            line.addAttribute(.block, value: index, range: NSRange(location: 0, length: line.length))
            result.append(line)
        }
        return result
    }

    static func inline(_ text: AttributedString, size: CGFloat, weight: UIFont.Weight = .regular, height: CGFloat? = nil,
                       color: UIColor = Odin.Ink.text, style: NSMutableParagraphStyle = .init()) -> NSMutableAttributedString {
        let lineHeight = Odin.pt(height ?? size * 21 / 14.5)
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        let plain = Odin.font(size, weight)
        // TextKit hangs a tall line from its bottom; this centres the text.
        let lift = (lineHeight - plain.lineHeight) / 2
        let result = NSMutableAttributedString()
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = Odin.font(size, intent.contains(.stronglyEmphasized) ? .semibold : weight)
            if intent.contains(.emphasized), let slanted = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) {
                font = UIFont(descriptor: slanted, size: 0)
            }
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .paragraphStyle: style, .baselineOffset: lift]
            let code = intent.contains(.code)
            if code {
                font = Odin.mono(size - 1)
                attributes[.codeChip] = true
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = Odin.Ink.link
            }
            attributes[.font] = font
            let piece = NSMutableAttributedString(string: String(text[run.range].characters), attributes: attributes)
            if code, piece.length > 0 {
                // Room for the chip's edges, so it does not touch its neighbours.
                let pad = Odin.pt(4.5)
                if result.length > 0 { result.addAttribute(.kern, value: pad, range: NSRange(location: result.length - 1, length: 1)) }
                piece.addAttribute(.kern, value: pad, range: NSRange(location: piece.length - 1, length: 1))
            }
            result.append(piece)
        }
        return result
    }

    /// Selected words as they are quoted: bare when they are all one thing,
    /// else with the paragraphs, lists and code they were written with.
    static func markdown(_ text: NSAttributedString) -> String {
        let all = NSRange(location: 0, length: text.length)
        var plain = true
        text.enumerateAttribute(.source, in: all) { source, _, _ in if source != nil { plain = false } }
        text.enumerateAttribute(.codeChip, in: all) { chip, range, _ in if chip != nil, range != all { plain = false } }
        guard !plain else { return text.string }
        var result = ""
        text.enumerateAttribute(.source, in: all) { source, range, _ in
            if let source = source as? String { result += source; return }
            text.enumerateAttribute(.codeChip, in: range) { chip, range, _ in
                let words = (text.string as NSString).substring(with: range)
                let ticks = words.contains("`") ? "``" : "`"
                result += chip == nil ? words : ticks + words + ticks
            }
        }
        return result
    }

    /// Where a table cell's list puts its markers, and how far each level of
    /// nesting moves the text in.
    static var cellGutter: CGFloat { Odin.pt(20) }
    static var cellLevel: CGFloat { Odin.pt(16) }

    /// A table cell. A list in one (`MarkdownBlock.cell`) sets a paragraph a
    /// line, indented to its level, with its marker drawn in the gutter
    /// (ChipLayout) rather than written, so a copy gives the items' text a
    /// line each.
    static func cell(_ text: AttributedString, weight: UIFont.Weight) -> NSAttributedString {
        guard text.runs.contains(where: { $0[CellMarker.self] != nil }) else { return inline(text, size: 13, weight: weight) }
        let rtl = rightToLeft(String(text.characters))
        let markerFont = Odin.font(13)
        let widest = text.runs.compactMap { $0[CellMarker.self] }.filter { !$0.isEmpty && $0 != "•" }
            .map { ($0 as NSString).size(withAttributes: [.font: markerFont]).width }.max() ?? 0
        let gutter = max(cellGutter, ceil(widest) + Odin.pt(6))
        let result = NSMutableAttributedString()
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.characters[start...].firstIndex(of: "\n") ?? text.endIndex
            // An empty line's attributes are on its line break.
            let head = text[start ..< text.characters.index(after: start)].runs.first?.attributes ?? AttributeContainer()
            let level = head[CellLevel.self] ?? 0
            let style = NSMutableParagraphStyle()
            style.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
            style.firstLineHeadIndent = level > 0 ? gutter + cellLevel * CGFloat(level - 1) : 0
            style.headIndent = style.firstLineHeadIndent
            if head[CellMarker.self] != nil, result.length > 0 { style.paragraphSpacingBefore = Odin.pt(2) }
            // Without the marker its first letter would be a run of its own, and code there two chips.
            var words = AttributedString(text[start ..< end])
            words[CellMarker.self] = nil
            words[CellLevel.self] = nil
            let line = inline(words, size: 13, weight: weight, style: style)
            if end < text.endIndex {
                let font = Odin.font(13, weight)
                line.append(NSAttributedString(string: "\n", attributes: [
                    .font: font, .foregroundColor: Odin.Ink.text, .paragraphStyle: style,
                    .baselineOffset: (style.minimumLineHeight - font.lineHeight) / 2,
                ]))
            }
            if let marker = head[CellMarker.self], !marker.isEmpty, line.length > 0 {
                line.addAttribute(.cellMarker, value: marker, range: NSRange(location: 0, length: 1))
                if gutter > cellGutter { line.addAttribute(.cellGutter, value: gutter, range: NSRange(location: 0, length: 1)) }
            }
            result.append(line)
            start = end < text.endIndex ? text.characters.index(after: end) : end
        }
        return result
    }

    /// A cell's widest line with its indent, which TextKit leaves out of a
    /// used rect when every line has one.
    static func naturalWidth(_ cell: NSAttributedString) -> CGFloat {
        var indent = CGFloat.greatestFiniteMagnitude
        cell.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: cell.length)) { value, _, _ in
            indent = min(indent, (value as? NSParagraphStyle)?.headIndent ?? 0)
        }
        return Measure.size(cell, width: 10_000).width + (cell.length > 0 ? indent : 0)
    }

    /// Whether text reads right to left, by its first letter.
    private static func rightToLeft(_ text: String) -> Bool {
        guard let letter = text.unicodeScalars.first(where: { $0.properties.isAlphabetic }) else { return false }
        return (0x0590 ... 0x08FF).contains(letter.value) || (0xFB1D ... 0xFDFF).contains(letter.value) || (0xFE70 ... 0xFEFF).contains(letter.value)
    }

    /// Enough colour to read a snippet by: words of the language, strings,
    /// numbers and comments.
    static func code(_ source: String, language: String?) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = Odin.pt(18)
        style.maximumLineHeight = Odin.pt(18)
        let font = Odin.mono(12)
        let result = NSMutableAttributedString(string: source, attributes: [
            .font: font, .foregroundColor: Odin.Ink.secondary, .paragraphStyle: style, .baselineOffset: (Odin.pt(18) - font.lineHeight) / 2,
        ])
        let language = language?.lowercased() ?? ""
        guard !["", "text", "txt", "plain", "output", "log"].contains(language), source.utf16.count < 20_000 else { return result }
        let whole = NSRange(location: 0, length: result.length)
        let hash = ["sh", "bash", "zsh", "fish", "shell", "python", "py", "ruby", "rb", "yaml", "yml", "toml"].contains(language)
        let colors = [Odin.Ink.muted, Odin.Ink.string, Odin.Ink.keyword, Odin.Ink.number, Odin.Ink.function, Odin.Ink.type]
        guard let expression = hash ? hashExpression : slashExpression else { return result }
        for match in expression.matches(in: source, range: whole) {
            for group in 1 ... 6 where match.range(at: group).location != NSNotFound {
                result.addAttribute(.foregroundColor, value: colors[group - 1], range: match.range(at: group))
            }
        }
        return result
    }

    /// Compiled once: a long chat has many code blocks.
    private static let hashExpression = expression(comment: "#[^\\n]*")
    private static let slashExpression = expression(comment: "//[^\\n]*|/\\*[\\s\\S]*?\\*/")

    private static func expression(comment: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: "(\(comment))|(\"(?:\\\\.|[^\"\\\\\\n])*\"|'(?:\\\\.|[^'\\\\\\n])*'|`(?:\\\\.|[^`\\\\])*`)|\\b(\(keywords))\\b|\\b(0x[0-9A-Fa-f_]+|\\d[\\d_]*(?:\\.\\d+)?)\\b|\\b([A-Za-z_]\\w*)(?=\\()|\\b([A-Z]\\w+)\\b")
    }

    private static let keywords = """
    as|async|await|break|case|catch|class|const|continue|def|default|defer|delete|do|elif|else|enum|except|export|extends|extension|false|final|finally|fn|for|from|func|function|guard|if|impl|implements|import|in|interface|is|lambda|let|loop|match|mod|mut|new|nil|None|null|package|private|proc|protocol|pub|public|raise|return|self|static|struct|super|switch|this|throw|throws|trait|true|True|False|try|type|typeof|undefined|use|using|var|void|when|where|while|with|yield
    """
}

/// A read-only text view that draws inline code in a bordered box and routes
/// link taps (local files, localhost previews, web links) back to the chat.
final class ProseText: UITextView, UITextViewDelegate {
    var onOpenLink: ((URL) -> Void)?

    init() {
        let storage = NSTextStorage(), layout = ChipLayout(), container = NSTextContainer(size: .zero)
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        super.init(frame: .zero, textContainer: container)
        isEditable = false
        isScrollEnabled = false
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        linkTextAttributes = [.foregroundColor: Odin.Ink.link]
        clipsToBounds = false
        delegate = self
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// The turn it is part of. Only an agent's can be quoted.
    private var turn: TurnView? {
        var view = superview
        while let current = view {
            if let turn = current as? TurnView { return turn }
            view = current.superview
        }
        return nil
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let onQuote = (turn as? AgentTurn)?.onQuote, range.length > 0, range.upperBound <= attributedText.length else { return nil }
        let words = Prose.markdown(attributedText.attributedSubstring(from: range))
        guard !words.allSatisfy(\.isWhitespace) else { return nil }
        let quote = UIAction(title: "Quote", image: OdinIcon.quote.image(14)) { [weak self] _ in
            self?.selectedTextRange = nil
            onQuote(words)
        }
        return UIMenu(children: [quote] + suggestedActions)
    }

    func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
        guard case let .link(url) = textItem.content, let onOpenLink else { return defaultAction }
        return UIAction { _ in onOpenLink(url) }
    }

    func height(_ width: CGFloat) -> CGFloat { Measure.size(attributedText, width: width).height }

    /// The block at a point (`Prose.string`), and the lines it covers.
    func block(at point: CGPoint) -> (index: Int, lines: CGRect)? {
        guard textStorage.length > 0 else { return nil }
        let at = layoutManager.characterIndexForGlyph(at: layoutManager.glyphIndex(for: point, in: textContainer))
        var range = NSRange()
        let all = NSRange(location: 0, length: textStorage.length)
        guard let index = textStorage.attribute(.block, at: min(at, all.length - 1), longestEffectiveRange: &range, in: all) as? Int else { return nil }
        var lines = CGRect.null
        layoutManager.enumerateLineFragments(forGlyphRange: layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)) { _, used, _, _, _ in
            lines = lines.union(used)
        }
        return (index, lines)
    }

    /// What also starts with holding the text, and keeps a menu around it
    /// waiting: dragging it, and its own menu for a link. Set aside while the
    /// turn has a menu, and given back when it has none.
    private var aside: (drags: Bool, menus: [any UIInteraction])?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        yieldHolding()
    }

    func yieldHolding() {
        if turn?.holds == true {
            guard aside == nil else { return }
            let menus = interactions.filter { $0 is UIContextMenuInteraction }
            aside = (textDragInteraction?.isEnabled ?? false, menus)
            textDragInteraction?.isEnabled = false
            menus.forEach(removeInteraction)
        } else if let (drags, menus) = aside {
            aside = nil
            textDragInteraction?.isEnabled = drags
            menus.forEach(addInteraction)
        }
    }

    override func addInteraction(_ interaction: any UIInteraction) {
        if interaction is UIContextMenuInteraction, aside != nil { aside?.menus.append(interaction) } else { super.addInteraction(interaction) }
    }

    /// Holding belongs to the turn's menu, when it has one. The two race
    /// otherwise, and whichever starts first wins. Selected words keep it.
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture is UILongPressGestureRecognizer, turn?.holds == true, !isSelected(at: gesture.location(in: self)) { return false }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    func deselect() {
        if selectedRange.length > 0 { selectedTextRange = nil }
    }

    /// Whether a point is on selected words or the handles at their ends.
    func isSelected(at point: CGPoint) -> Bool {
        guard let range = selectedTextRange, !range.isEmpty else { return false }
        return selectionRects(for: range).contains { $0.rect.insetBy(dx: -22, dy: -22).contains(point) }
    }
}

/// Text sizes from one TextKit stack set up like `ProseText`'s. Asking a
/// UITextView instead lays its text out again and redraws it, every time.
@MainActor
enum Measure {
    private static let storage = NSTextStorage()
    private static let container: NSTextContainer = {
        let container = NSTextContainer(size: .zero)
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        return container
    }()

    static func size(_ text: NSAttributedString, width: CGFloat) -> CGSize {
        let container = container
        guard let layout = container.layoutManager, text.length > 0 else { return .zero }
        container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        storage.setAttributedString(text)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        return CGSize(width: ceil(used.width), height: ceil(used.height))
    }

    /// The height of a text at a width, and where each of its lines (as
    /// split by newlines, not by wrapping) starts.
    static func lines(_ text: NSAttributedString, width: CGFloat) -> (height: CGFloat, starts: [CGFloat]) {
        let container = container
        guard let layout = container.layoutManager, text.length > 0 else { return (0, []) }
        container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        storage.setAttributedString(text)
        layout.ensureLayout(for: container)
        let string = text.string as NSString
        var starts: [CGFloat] = [], location = 0
        while true {
            starts.append(location < string.length
                ? layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: location), effectiveRange: nil).minY
                : layout.extraLineFragmentRect.minY)
            let next = string.range(of: "\n", range: NSRange(location: location, length: string.length - location))
            if next.location == NSNotFound { break }
            location = next.upperBound
        }
        return (ceil(layout.usedRect(for: container).height), starts)
    }
}

/// A code block in a chat wraps a line too long for it, unless the reader
/// turned that off; which ones were, until the app quits. A block is named by
/// its message and its place among the message's code blocks, so it keeps its
/// state while the reply streams, and the same code in two places does not
/// share it.
@MainActor
enum CodeWrap {
    private static var unwrapped: Set<String> = []

    static func isOn(_ key: String?) -> Bool { key.map { !unwrapped.contains($0) } ?? false }

    static func toggle(_ key: String) {
        if unwrapped.remove(key) == nil { unwrapped.insert(key) }
    }
}

/// A part of a reply, set in type once and measured once per width, shared by
/// the chat's measuring and the views that show it.
@MainActor
final class SetPart {
    let part: ProsePart
    /// Text, quote and code.
    let text: NSAttributedString
    /// A table's cells, the width of each column and the height of each row.
    let cells: [[NSAttributedString]]
    let columns: [CGFloat], rows: [CGFloat]
    /// A code block's size before any wrapping.
    let natural: CGSize
    private var measured: (width: CGFloat, wrapped: Bool, height: CGFloat)?

    /// A wrapped code block at one width: the width its text wraps at, how
    /// tall that makes it, and the line numbers beside it.
    struct Wrap {
        let width: CGFloat, height: CGFloat
        let gutter: CGFloat
        let numbers: NSAttributedString
    }

    private var wrapped: (width: CGFloat, wrap: Wrap)?
    /// The text size it was set in.
    private let scale = Odin.scale

    private init(_ part: ProsePart) {
        self.part = part
        var cells: [[NSAttributedString]] = [], columns: [CGFloat] = [], rows: [CGFloat] = [], natural = CGSize.zero
        switch part {
        case let .text(blocks): text = Prose.string(blocks)
        case let .quote(value): text = Prose.inline(value, size: Odin.body, color: Odin.Ink.secondary)
        case let .code(language, code):
            text = Prose.code(code, language: language)
            natural = Measure.size(text, width: 10_000)
        case let .table(header, body):
            text = NSAttributedString()
            let count = header.count
            cells = ([header] + body).enumerated().map { index, row in
                (0 ..< count).map { column in
                    Prose.cell(column < row.count ? row[column] : "", weight: index == 0 ? .semibold : .regular)
                }
            }
            columns = (0 ..< count).map { column in
                min(Odin.pt(200), cells.map { Prose.naturalWidth($0[column]) + 2 }.max() ?? 0)
            }
            rows = cells.map { row in (zip(row, columns).map { Measure.size($0, width: $1).height }.max() ?? 0) + Odin.pt(14) }
        case .media: text = NSAttributedString()
        case .rule: text = NSAttributedString()
        }
        self.cells = cells
        self.columns = columns
        self.rows = rows
        self.natural = natural
    }

    func height(_ width: CGFloat, wrapped: Bool = false) -> CGFloat {
        if let measured, measured.width == width, measured.wrapped == wrapped { return measured.height }
        let height = switch part {
        case .text: Measure.size(text, width: width).height
        case .quote: Measure.size(text, width: width - Odin.pt(14)).height
        case .code: Odin.pt(34) + (wrapped && overflows(width) ? wrap(width).height : natural.height) + Odin.pt(26)
        case .table: rows.reduce(0, +)
        case let .media(alt, url, _): MediaBlockView.height(for: width, url: url, hasCaption: !alt.isEmpty)
        case .rule: Odin.pt(13)
        }
        measured = (width, wrapped, height)
        return height
    }

    /// Whether a code block has a line too long for a block this wide.
    func overflows(_ width: CGFloat) -> Bool { ceil(natural.width) + 2 > width - Odin.pt(14) * 2 }

    /// A code block wrapped to fit a block this wide, for one with a line too
    /// long for it. Wrapping breaks at spaces, and inside a word only when the
    /// word alone does not fit. Each line has its number on its first row, so a
    /// wrapped row reads apart from a real line break; a lone line needs none.
    func wrap(_ width: CGFloat) -> Wrap {
        if let wrapped, wrapped.width == width { return wrapped.wrap }
        let font = Odin.mono(12), line = Odin.pt(18)
        let count = text.string.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
        let gutter = count > 1 ? ceil(digit * CGFloat(String(count).count)) + Odin.pt(12) : 0
        let room = max(Odin.pt(40), width - Odin.pt(14) * 2 - gutter)
        let (height, starts) = Measure.lines(text, width: room)
        // One number per line of the source, on its first row: each number
        // is followed by the space its line's other rows take.
        let numbers = NSMutableAttributedString()
        for (index, start) in starts.enumerated() where gutter > 0 {
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = line
            style.maximumLineHeight = line
            style.alignment = .right
            if index + 1 < starts.count { style.paragraphSpacing = max(0, starts[index + 1] - start - line) }
            numbers.append(NSAttributedString(string: "\(index + 1)" + (index + 1 < starts.count ? "\n" : ""), attributes: [
                .font: font, .foregroundColor: Odin.Ink.muted, .paragraphStyle: style, .baselineOffset: (line - font.lineHeight) / 2,
            ]))
        }
        let wrap = Wrap(width: room, height: height, gutter: gutter, numbers: numbers)
        wrapped = (width, wrap)
        return wrap
    }

    private static var cache: [ProsePart: SetPart] = [:]
    private static var scale: CGFloat = 0

    /// The same part asked for again, as it is on every update of a chat,
    /// comes back already set.
    static func of(_ part: ProsePart) -> SetPart {
        // A new text size sets everything again.
        if scale != Odin.scale || cache.count > 4000 {
            cache.removeAll()
            scale = Odin.scale
        }
        if let known = cache[part] { return known }
        let set = SetPart(part)
        cache[part] = set
        return set
    }

    /// For a reply that changed: a part that is as it `was` stays. While the
    /// reply is `arriving` its last part is another one every few words, and
    /// none of those is ever asked for again.
    static func of(_ part: ProsePart, was: SetPart?, arriving: Bool) -> SetPart {
        let same = was.flatMap { $0.scale == Odin.scale && $0.part == part ? $0 : nil }
        if arriving { return same ?? SetPart(part) }
        if let same, cache[part] == nil { cache[part] = same }
        return of(part)
    }
}

private final class ChipLayout: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphs, at: origin)
        guard let storage = textStorage, let container = textContainers.first, let context = UIGraphicsGetCurrentContext() else { return }
        MainActor.assumeIsolated {
            storage.enumerateAttribute(.codeChip, in: characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)) { value, range, _ in
                guard value != nil else { return }
                let chip = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                enumerateLineFragments(forGlyphRange: chip) { _, _, _, line, _ in
                    // Code that wraps ends its box with its last letter, not
                    // at the edge of the column.
                    var part = self.characterRange(forGlyphRange: NSIntersectionRange(line, chip), actualGlyphRange: nil)
                    let text = storage.string as NSString
                    while part.length > 0, text.character(at: part.upperBound - 1) == 32 { part.length -= 1 }
                    guard part.length > 0 else { return }
                    let rect = self.boundingRect(forGlyphRange: self.glyphRange(forCharacterRange: part, actualCharacterRange: nil), in: container)
                    // The kern after the last letter belongs to the box.
                    let spare = part.upperBound == range.upperBound ? 0 : Odin.pt(4.5)
                    let height = Odin.pt(18)
                    // The trailing kern belongs to the chip's right edge.
                    let box = CGRect(x: rect.minX - Odin.pt(3), y: rect.midY - height / 2, width: rect.width + Odin.pt(1.5) + spare, height: height)
                        .offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: 0.5, dy: 0.5)
                    let path = UIBezierPath(roundedRect: box, cornerRadius: Odin.pt(4.5))
                    context.saveGState()
                    Odin.Ink.hover.setFill()
                    path.fill()
                    Odin.Ink.border.setStroke()
                    path.lineWidth = 1
                    path.stroke()
                    context.restoreGState()
                }
            }
            storage.enumerateAttribute(.cellMarker, in: characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)) { value, range, _ in
                guard let marker = value as? String, let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle else { return }
                let gutter = storage.attribute(.cellGutter, at: range.location, effectiveRange: nil) as? CGFloat ?? Prose.cellGutter
                self.drawMarker(marker, gutter: gutter, style: style, line: self.lineFragmentUsedRect(forGlyphAt: self.glyphIndexForCharacter(at: range.location), effectiveRange: nil),
                                width: container.size.width, origin: origin)
            }
        }
    }

    /// A cell list item's bullet or number, in the gutter before its first
    /// line: left of the text, or right of it when the text reads right to left.
    @MainActor
    private func drawMarker(_ marker: String, gutter: CGFloat, style: NSParagraphStyle, line: CGRect, width: CGFloat, origin: CGPoint) {
        let rtl = style.baseWritingDirection == .rightToLeft, bullet = marker == "•"
        // Right to left, the period sits left of the digits, as on the Mac.
        let shown = rtl && !bullet ? "." + marker.dropLast() : marker
        let attributes: [NSAttributedString.Key: Any] = [.font: Odin.font(13), .foregroundColor: Odin.Ink.muted]
        let size = (shown as NSString).size(withAttributes: attributes)
        let edge = rtl ? width - style.headIndent : style.headIndent, inset = bullet ? Prose.cellGutter - Odin.pt(5) : gutter
        let x = rtl ? edge + inset - size.width : edge - inset
        // Lines are a fixed height with their text centred in it.
        let y = line.maxY - style.minimumLineHeight / 2 - size.height / 2
        (shown as NSString).draw(at: CGPoint(x: origin.x + x, y: origin.y + y), withAttributes: attributes)
    }
}

extension UIScrollView {
    /// A scroller inside a turn (code, a table, the steps) has no bars over
    /// it, so it needs no edge effects; leaving them on costs every frame a
    /// long chat scrolls.
    func withoutEdgeEffects() {
        if #available(iOS 26.0, *) {
            for effect in [topEdgeEffect, bottomEdgeEffect, leftEdgeEffect, rightEdgeEffect] { effect.isHidden = true }
        }
    }
}

/// Views of parts no reply shows now, for the next one that has such a part.
/// A text view is slow to make, and turns differ in what they are made of.
@MainActor
enum SpareParts {
    private static var views: [ObjectIdentifier: [UIView]] = [:]
    /// Some are made for one text size, so after a change to it none are shared.
    private static let scale = Odin.scale

    static func take<Part: UIView>(_ make: () -> Part) -> Part {
        guard scale == Odin.scale else { return make() }
        return views[ObjectIdentifier(Part.self)]?.popLast() as? Part ?? make()
    }

    /// `view` is as good as new here: nothing of what it showed is left to see.
    static func keep(_ view: UIView) {
        guard scale == Odin.scale else { return }
        switch view {
        case let text as ProseText: text.deselect()
        case let quote as QuoteView: quote.rewind()
        case let code as CodeView: code.rewind()
        case let table as TableView: table.rewind()
        // Would keep its picture in memory after the chat is closed.
        case is MediaBlockView: return
        default: break
        }
        // A sent message hides the texts it has no words for.
        view.isHidden = false
        let kind = ObjectIdentifier(type(of: view))
        if views[kind, default: []].count < 24 { views[kind, default: []].append(view) }
    }
}

/// Anything that can say how tall it is at a width.
@MainActor
protocol Sized: UIView {
    func height(_ width: CGFloat) -> CGFloat
}

extension ProseText: Sized {}

final class QuoteView: UIView, Sized {
    private let text = ProseText(), bar = UIView()
    var onOpenLink: ((URL) -> Void)? {
        get { text.onOpenLink }
        set { text.onOpenLink = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        bar.backgroundColor = Odin.Ink.borderStrong
        bar.layer.cornerRadius = Odin.pt(1.25)
        addSubview(bar)
        addSubview(text)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var shown: SetPart?

    /// Ready for another quote.
    func rewind() { text.deselect() }

    func set(_ part: SetPart) {
        guard part !== shown else { return }
        shown = part
        text.attributedText = part.text
    }

    func height(_ width: CGFloat) -> CGFloat { shown?.height(width) ?? 0 }

    override func layoutSubviews() {
        super.layoutSubviews()
        bar.frame = CGRect(x: 0, y: 0, width: Odin.pt(2.5), height: bounds.height)
        text.frame = CGRect(x: Odin.pt(14), y: 0, width: bounds.width - Odin.pt(14), height: bounds.height)
    }
}

final class CodeView: UIView, Sized {
    private let box = BorderedView(), language = UILabel(Odin.mono(11.5), Odin.Ink.muted), line = UIView()
    private let copyButton = OdinButton(), wrapButton = OdinButton(), scroll = UIScrollView(), text = ProseText(), numbers = ProseText()
    private var source = ""
    private var shown: SetPart?
    /// Names the block for `CodeWrap`; a block without one cannot wrap.
    var key: String? { didSet { if key != oldValue { setNeedsLayout() } } }
    /// The reader wrapped or unwrapped this block, which changes its height.
    var onWrap: () -> Void = {}
    private var wrapped: Bool { CodeWrap.isOn(key) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        box.backgroundColor = Odin.Ink.surface2
        box.layer.cornerRadius = Odin.pt(12)
        box.clipsToBounds = true
        line.backgroundColor = Odin.Ink.border
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        scroll.withoutEdgeEffects()
        copyButton.setTitle("Copy", for: .normal)
        copyButton.titleLabel?.font = Odin.font(12)
        copyButton.setTitleColor(Odin.Ink.secondary, for: .normal)
        copyButton.reach = 6
        copyButton.radius = Odin.pt(7)
        copyButton.onTap = { [weak self] in self?.copySource() }
        wrapButton.setTitle("Wrap", for: .normal)
        wrapButton.titleLabel?.font = Odin.font(12)
        wrapButton.setTitleColor(Odin.Ink.secondary, for: .normal)
        wrapButton.setTitleColor(Odin.Ink.text, for: .selected)
        wrapButton.reach = 6
        wrapButton.radius = Odin.pt(7)
        wrapButton.accessibilityLabel = "Wrap lines"
        wrapButton.accessibilityIdentifier = "code-wrap"
        wrapButton.onTap = { [weak self] in self?.toggleWrap() }
        // The line numbers are not part of the code: they cannot be selected,
        // copied or read aloud.
        numbers.isSelectable = false
        numbers.isUserInteractionEnabled = false
        numbers.accessibilityElementsHidden = true
        addSubview(box)
        for view in [language, wrapButton, copyButton, line, scroll] as [UIView] { box.addSubview(view) }
        scroll.addSubview(numbers)
        scroll.addSubview(text)
    }

    /// Ready for other code.
    func rewind() {
        scroll.contentOffset = .zero
        text.deselect()
        copyButton.setTitle("Copy", for: .normal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ part: SetPart) {
        if part !== shown {
            shown = part
            setNeedsLayout()
        }
        guard case let .code(name, code) = part.part, code != source || name ?? "" != language.text else { return }
        if !source.isEmpty, !code.hasPrefix(source) { scroll.contentOffset = .zero }
        source = code
        language.text = name ?? ""
        text.attributedText = part.text
    }

    private func toggleWrap() {
        guard let key else { return }
        Haptics.play(.pick)
        CodeWrap.toggle(key)
        scroll.contentOffset = .zero
        setNeedsLayout()
        onWrap()
    }

    private func copySource() {
        UIPasteboard.general.string = source
        Haptics.play(.light)
        copyButton.setTitle("Copied", for: .normal)
        setNeedsLayout()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.copyButton.setTitle("Copy", for: .normal)
            self?.setNeedsLayout()
        }
    }

    func height(_ width: CGFloat) -> CGFloat { shown?.height(width, wrapped: wrapped) ?? 0 }

    override func layoutSubviews() {
        super.layoutSubviews()
        box.frame = bounds
        guard bounds.width > 0 else { return }
        let head = Odin.pt(34), side = Odin.pt(14), wrapped = wrapped, overflows = shown?.overflows(bounds.width) == true
        copyButton.sizeToFit()
        let width = copyButton.titleLabel!.intrinsicContentSize.width + Odin.pt(14)
        copyButton.frame = CGRect(x: bounds.width - Odin.pt(7) - width, y: Odin.pt(5), width: width, height: head - Odin.pt(10))
        // Only where it would change something: a line too long for the block.
        wrapButton.isHidden = key == nil || !overflows
        wrapButton.isSelected = wrapped
        // Read as a switch that is on or off.
        wrapButton.accessibilityTraits = wrapped ? [.button, .toggleButton, .selected] : [.button, .toggleButton]
        wrapButton.fill = wrapped ? Odin.Ink.hover : .clear
        let wrapWidth = wrapButton.titleLabel!.intrinsicContentSize.width + Odin.pt(14)
        // As far apart as the buttons reach, so neither takes the other's taps.
        wrapButton.frame = CGRect(x: copyButton.frame.minX - wrapButton.reach - wrapWidth, y: copyButton.frame.minY, width: wrapWidth, height: copyButton.frame.height)
        language.frame = CGRect(x: side, y: 0, width: max(0, (wrapButton.isHidden ? copyButton : wrapButton).frame.minX - side), height: head)
        line.frame = CGRect(x: 0, y: head, width: bounds.width, height: 1)
        scroll.frame = CGRect(x: 0, y: head + 1, width: bounds.width, height: max(0, bounds.height - head - 1))
        if wrapped, overflows, let wrap = shown?.wrap(bounds.width) {
            numbers.isHidden = wrap.gutter == 0
            if numbers.attributedText != wrap.numbers { numbers.attributedText = wrap.numbers }
            numbers.frame = CGRect(x: side, y: Odin.pt(13) - 1, width: max(0, wrap.gutter - Odin.pt(12)), height: wrap.height)
            text.frame = CGRect(x: side + wrap.gutter, y: Odin.pt(13) - 1, width: wrap.width, height: wrap.height)
            scroll.contentSize = scroll.bounds.size
            scroll.contentOffset = .zero
        } else {
            numbers.isHidden = true
            let size = shown?.natural ?? .zero
            text.frame = CGRect(x: side, y: Odin.pt(13) - 1, width: ceil(size.width) + 2, height: ceil(size.height))
            scroll.contentSize = CGSize(width: text.frame.maxX + side, height: scroll.bounds.height)
        }
    }
}

final class TableView: UIView, Sized {
    private let box = BorderedView(), scroll = UIScrollView(), head = UIView()
    private var cells: [[ProseText]] = []
    private var lines: [UIView] = []
    private var columns: [CGFloat] = [], rows: [CGFloat] = []
    var onOpenLink: ((URL) -> Void)? {
        didSet {
            for row in cells { for cell in row { cell.onOpenLink = onOpenLink } }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        box.layer.cornerRadius = Odin.pt(10)
        box.clipsToBounds = true
        head.backgroundColor = Odin.Ink.hover
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        scroll.withoutEdgeEffects()
        addSubview(box)
        box.addSubview(scroll)
        scroll.addSubview(head)
    }

    /// Ready for another table.
    func rewind() {
        scroll.contentOffset = .zero
        for row in cells { row.forEach { $0.deselect() } }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var shown: SetPart?

    func set(_ part: SetPart) {
        guard part !== shown else { return }
        shown = part
        // Cells and lines are kept for the next table, in the order they are read.
        var spare = ArraySlice(cells.flatMap { $0 })
        cells = part.cells.map { row in
            row.map { string in
                let cell = spare.popFirst() ?? SpareParts.take { ProseText() }
                cell.onOpenLink = onOpenLink
                cell.attributedText = string
                if cell.superview == nil { scroll.addSubview(cell) }
                return cell
            }
        }
        spare.forEach { $0.removeFromSuperview(); SpareParts.keep($0) }
        let count = max(0, part.cells.count - 1)
        while lines.count < count {
            let line = UIView()
            line.backgroundColor = Odin.Ink.border
            scroll.addSubview(line)
            lines.append(line)
        }
        while lines.count > count { lines.removeLast().removeFromSuperview() }
        columns = part.columns
        rows = part.rows
        setNeedsLayout()
    }

    func height(_ width: CGFloat) -> CGFloat { rows.reduce(0, +) }

    override func layoutSubviews() {
        super.layoutSubviews()
        box.frame = bounds
        scroll.frame = bounds
        let side = Odin.pt(12)
        let natural = columns.reduce(0) { $0 + $1 + side * 2 }
        // A narrow table fills the column, as on the Mac.
        let spare = max(0, bounds.width - natural) / CGFloat(max(columns.count, 1))
        var y: CGFloat = 0
        for (index, row) in cells.enumerated() {
            var x: CGFloat = 0
            for (cell, width) in zip(row, columns) {
                cell.frame = CGRect(x: x + side, y: y + Odin.pt(7), width: width, height: rows[index] - Odin.pt(14))
                x += width + side * 2 + spare
            }
            if index > 0 { lines[index - 1].frame = CGRect(x: 0, y: y, width: max(natural, bounds.width), height: 1) }
            y += rows[index]
        }
        head.frame = CGRect(x: 0, y: 0, width: max(natural, bounds.width), height: rows.first ?? 0)
        scroll.contentSize = CGSize(width: max(natural, bounds.width), height: bounds.height)
    }
}

final class RuleView: UIView, Sized {
    private let line = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        line.backgroundColor = Odin.Ink.border
        addSubview(line)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func height(_ width: CGFloat) -> CGFloat { Odin.pt(13) }
    override func layoutSubviews() {
        super.layoutSubviews()
        line.frame = CGRect(x: 0, y: bounds.midY, width: bounds.width, height: 1)
    }
}

/// Inline image, GIF, or video rendered right inside an agent reply. Tapping opens
/// `FilePreviewController` (full native AVPlayer for videos, zoomable viewer for images).
final class MediaBlockView: UIView, Sized {
    var onOpen: ((String, Bool) -> Void)?

    private let frameBox = BorderedView()
    private let imageView = UIImageView()
    private let playBadge = UIView()
    private let playIcon = UIImageView()
    private let durationLabel = UILabel()
    private let fallbackLabel = UILabel(Odin.font(12.5), Odin.Ink.muted)
    private let captionLabel = UILabel(Odin.font(12), Odin.Ink.muted)
    private var currentKey = ""
    private var mediaURL = ""
    private var isVideo = false
    private var isAudio = false
    private var playIconShift: CGFloat = 1.5 // a triangle looks centred a little to the right
    private var loadTask: Task<Void, Never>?
    private var load: (@MainActor () async -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        frameBox.backgroundColor = Odin.Ink.surface2
        frameBox.layer.cornerRadius = Odin.pt(12)
        frameBox.layer.cornerCurve = .continuous
        frameBox.clipsToBounds = true
        frameBox.isUserInteractionEnabled = true
        frameBox.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true

        playBadge.backgroundColor = UIColor.black.withAlphaComponent(0.58)
        playBadge.isUserInteractionEnabled = false
        playIcon.image = UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
        playIcon.tintColor = .white
        playIcon.contentMode = .center
        playBadge.addSubview(playIcon)

        durationLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 11 * Odin.scale, weight: .medium)
        durationLabel.textColor = .white
        durationLabel.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        durationLabel.textAlignment = .center
        durationLabel.layer.cornerRadius = Odin.pt(5)
        durationLabel.clipsToBounds = true
        durationLabel.isHidden = true

        fallbackLabel.textAlignment = .center
        fallbackLabel.lineBreakMode = .byTruncatingMiddle
        fallbackLabel.isHidden = true

        captionLabel.lineBreakMode = .byTruncatingTail
        captionLabel.isHidden = true

        addSubview(frameBox)
        for v in [imageView, fallbackLabel, playBadge, durationLabel] as [UIView] { frameBox.addSubview(v) }
        addSubview(captionLabel)
        NotificationCenter.default.addObserver(self, selector: #selector(thumbChanged), name: SessionMediaCache.thumbChanged, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Audio is one row, a play button and its name: there is no picture to make room for.
    static var audioHeight: CGFloat { Odin.pt(56) }

    static func isAudio(_ url: String) -> Bool {
        if FilePreviewKind.classify(path: url) == .audio { return true }
        return FilePreviewKind.oggExtensions.contains((url as NSString).pathExtension.lowercased())
    }

    static func height(for width: CGFloat, url: String, hasCaption: Bool) -> CGFloat {
        if isAudio(url) { return audioHeight }
        let mediaH = min(Odin.pt(230), max(Odin.pt(150), round(width * 9 / 16)))
        return mediaH + (hasCaption ? Odin.pt(22) : 0)
    }

    func height(_ width: CGFloat) -> CGFloat {
        Self.height(for: width, url: mediaURL, hasCaption: !captionLabel.isHidden)
    }

    func configure(alt: String, url: String, isVideo: Bool, sessionID: String, client: DiriClient?) {
        let key = "\(sessionID)|\(url)|\(isVideo ? "v" : "i")"
        mediaURL = url
        self.isVideo = isVideo
        isAudio = Self.isAudio(url)
        captionLabel.text = alt
        captionLabel.isHidden = alt.isEmpty || isAudio
        playBadge.isHidden = !isVideo && !isAudio
        playBadge.backgroundColor = isAudio ? Odin.Ink.surface3 : UIColor.black.withAlphaComponent(0.58)
        playIcon.tintColor = isAudio ? Odin.Ink.primary : .white
        // One this system can't play opens as a file, and doesn't promise more.
        let plays = !isAudio || FilePreviewKind.classify(path: url) == .audio
        playIcon.image = UIImage(systemName: plays ? "play.fill" : "doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
        playIconShift = plays ? 1.5 : 0
        fallbackLabel.textAlignment = isAudio ? .natural : .center
        fallbackLabel.textColor = isAudio ? Odin.Ink.primary : Odin.Ink.muted
        frameBox.isAccessibilityElement = true
        frameBox.accessibilityTraits = .button
        let name = (url as NSString).lastPathComponent
        frameBox.accessibilityLabel = isAudio ? "\(plays ? "Play audio" : "Open file") \(alt.isEmpty ? name : alt)" : isVideo ? (alt.isEmpty ? "Play video \((url as NSString).lastPathComponent)" : "Play video \(alt)")
            : (alt.isEmpty ? "View image \((url as NSString).lastPathComponent)" : alt)
        frameBox.accessibilityIdentifier = isAudio ? "inline-audio" : isVideo ? "inline-video" : "inline-image"

        guard key != currentKey else { return }
        currentKey = key
        loadTask?.cancel()
        imageView.image = nil
        durationLabel.isHidden = true
        fallbackLabel.text = isAudio && !alt.isEmpty ? alt : name
        fallbackLabel.isHidden = false
        // It comes from the Mac when it is played, not for being on screen.
        load = nil
        if isAudio { return }

        if let cached = SessionMediaCache.shared.cachedThumb(for: key) { apply(cached) }
        load = { [weak self] in
            let thumb = await SessionMediaCache.shared.thumb(client: client, sessionID: sessionID, url: url, isVideo: isVideo)
            guard let self, self.currentKey == key, !Task.isCancelled else { return }
            if let thumb, thumb.image !== self.imageView.image { self.apply(thumb) }
        }
        reload()
    }

    /// Looks whether the Mac has a newer picture; the one shown stays until it's here.
    private func reload() {
        guard let load else { return }
        loadTask?.cancel()
        loadTask = Task { await load() }
    }

    /// Another block showed the same file and found it changed.
    @objc private func thumbChanged(_ note: Notification) {
        guard note.object as? String == currentKey, let thumb = SessionMediaCache.shared.cachedThumb(for: currentKey) else { return }
        apply(thumb)
    }

    private func apply(_ thumb: SessionMediaCache.MediaThumb) {
        imageView.image = thumb.image
        imageView.contentMode = isVideo ? .scaleAspectFill : .scaleAspectFit
        fallbackLabel.isHidden = true
        if let dur = thumb.duration, dur > 0 {
            let secs = Int(round(dur))
            durationLabel.text = String(format: "%d:%02d", secs / 60, secs % 60)
            durationLabel.isHidden = false
            setNeedsLayout()
        } else {
            durationLabel.isHidden = true
        }
    }

    @objc private func tapped() {
        Haptics.play(.light)
        onOpen?(mediaURL, isVideo)
        reload() // so closing the preview doesn't show the old picture under it
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let capH: CGFloat = captionLabel.isHidden ? 0 : Odin.pt(22)
        let boxH = max(0, bounds.height - capH)
        frameBox.frame = CGRect(x: 0, y: 0, width: bounds.width, height: boxH)
        imageView.frame = frameBox.bounds
        let badgeSide = Odin.pt(isAudio ? 36 : 44)
        playBadge.frame = CGRect(x: isAudio ? Odin.pt(10) : (bounds.width - badgeSide) / 2, y: (boxH - badgeSide) / 2, width: badgeSide, height: badgeSide)
        playBadge.layer.cornerRadius = badgeSide / 2
        playIcon.frame = playBadge.bounds.offsetBy(dx: playIconShift, dy: 0)
        if isAudio {
            let left = playBadge.frame.maxX + Odin.pt(12)
            fallbackLabel.frame = CGRect(x: left, y: 0, width: max(0, bounds.width - left - Odin.pt(14)), height: boxH)
        } else if isVideo {
            fallbackLabel.frame = CGRect(x: 16, y: playBadge.frame.maxY + Odin.pt(8), width: max(0, bounds.width - 32), height: Odin.pt(18))
        } else {
            fallbackLabel.frame = frameBox.bounds.insetBy(dx: 16, dy: 8)
        }
        if !durationLabel.isHidden {
            durationLabel.sizeToFit()
            let w = ceil(durationLabel.bounds.width) + Odin.pt(12)
            let h = Odin.pt(20)
            durationLabel.frame = CGRect(x: bounds.width - w - Odin.pt(8), y: boxH - h - Odin.pt(8), width: w, height: h)
        }
        if !captionLabel.isHidden {
            captionLabel.frame = CGRect(x: Odin.pt(2), y: boxH + Odin.pt(4), width: bounds.width - Odin.pt(4), height: Odin.pt(16))
        }
    }
}
