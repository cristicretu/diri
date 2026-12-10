import UIKit

/// A reply's Markdown as Odin sets it. Neighbouring paragraphs, lists and
/// headings share one text view, so a selection can run across them; code and
/// tables get their own.
enum ProsePart: Hashable {
    case text([MarkdownBlock])
    case quote(AttributedString)
    case code(language: String?, String)
    case table(header: [AttributedString], rows: [[AttributedString]])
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
        }
    }
}

extension NSAttributedString.Key {
    static let codeChip = NSAttributedString.Key("odin.codeChip")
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
                line.insert(lead, at: 0)
            default: continue
            }
            if !last { line.append(NSAttributedString(string: "\n", attributes: line.length > 0 ? line.attributes(at: line.length - 1, effectiveRange: nil) : [:])) }
            if let end = line.length > 0 ? NSRange(location: line.length - 1, length: 1) : nil, !last { line.removeAttribute(.codeChip, range: end) }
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
        let comment = hash ? "#[^\\n]*" : "//[^\\n]*|/\\*[\\s\\S]*?\\*/"
        let pattern = "(\(comment))|(\"(?:\\\\.|[^\"\\\\\\n])*\"|'(?:\\\\.|[^'\\\\\\n])*'|`(?:\\\\.|[^`\\\\])*`)|\\b(\(keywords))\\b|\\b(0x[0-9A-Fa-f_]+|\\d[\\d_]*(?:\\.\\d+)?)\\b"
        let colors = [Odin.Ink.muted, Odin.Ink.string, Odin.Ink.keyword, Odin.Ink.number]
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return result }
        for match in expression.matches(in: source, range: whole) {
            for group in 1 ... 4 where match.range(at: group).location != NSNotFound {
                result.addAttribute(.foregroundColor, value: colors[group - 1], range: match.range(at: group))
            }
        }
        return result
    }

    private static let keywords = """
    as|async|await|break|case|catch|class|const|continue|def|default|defer|delete|do|elif|else|enum|except|export|extends|extension|false|final|finally|fn|for|from|func|function|guard|if|impl|implements|import|in|interface|is|lambda|let|loop|match|mod|mut|new|nil|None|null|package|private|proc|protocol|pub|public|raise|return|self|static|struct|super|switch|this|throw|throws|trait|true|True|False|try|type|typeof|undefined|use|using|var|void|when|where|while|with|yield
    """
}

/// A read-only text view that draws inline code in a bordered box.
final class ProseText: UITextView, UITextViewDelegate {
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
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func height(_ width: CGFloat) -> CGFloat {
        ceil(sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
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
        }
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

    override init(frame: CGRect) {
        super.init(frame: frame)
        bar.backgroundColor = Odin.Ink.borderStrong
        bar.layer.cornerRadius = Odin.pt(1.25)
        addSubview(bar)
        addSubview(text)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ value: AttributedString) { text.attributedText = Prose.inline(value, size: Odin.body, color: Odin.Ink.secondary) }
    func height(_ width: CGFloat) -> CGFloat { text.height(width - Odin.pt(14)) }

    override func layoutSubviews() {
        super.layoutSubviews()
        bar.frame = CGRect(x: 0, y: 0, width: Odin.pt(2.5), height: bounds.height)
        text.frame = CGRect(x: Odin.pt(14), y: 0, width: bounds.width - Odin.pt(14), height: bounds.height)
    }
}

final class CodeView: UIView, Sized {
    private let box = BorderedView(), language = UILabel(Odin.mono(11.5), Odin.Ink.muted), line = UIView()
    private let copyButton = OdinButton(), scroll = UIScrollView(), text = ProseText()
    private var source = ""
    private var size = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        box.backgroundColor = Odin.Ink.surface2
        box.layer.cornerRadius = Odin.pt(12)
        box.clipsToBounds = true
        line.backgroundColor = Odin.Ink.border
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        copyButton.setTitle("Copy", for: .normal)
        copyButton.titleLabel?.font = Odin.font(12)
        copyButton.setTitleColor(Odin.Ink.secondary, for: .normal)
        copyButton.reach = 6
        copyButton.radius = Odin.pt(7)
        copyButton.onTap = { [weak self] in self?.copySource() }
        addSubview(box)
        for view in [language, copyButton, line, scroll] as [UIView] { box.addSubview(view) }
        scroll.addSubview(text)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ code: String, language name: String?) {
        guard code != source || name ?? "" != language.text else { return }
        source = code
        language.text = name ?? ""
        text.attributedText = Prose.code(code, language: name)
        size = text.sizeThatFits(CGSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude))
        setNeedsLayout()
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

    func height(_ width: CGFloat) -> CGFloat { Odin.pt(34) + ceil(size.height) + Odin.pt(26) }

    override func layoutSubviews() {
        super.layoutSubviews()
        box.frame = bounds
        let head = Odin.pt(34), side = Odin.pt(14)
        copyButton.sizeToFit()
        let width = copyButton.titleLabel!.intrinsicContentSize.width + Odin.pt(14)
        copyButton.frame = CGRect(x: bounds.width - Odin.pt(7) - width, y: Odin.pt(5), width: width, height: head - Odin.pt(10))
        language.frame = CGRect(x: side, y: 0, width: copyButton.frame.minX - side, height: head)
        line.frame = CGRect(x: 0, y: head, width: bounds.width, height: 1)
        scroll.frame = CGRect(x: 0, y: head + 1, width: bounds.width, height: bounds.height - head - 1)
        text.frame = CGRect(x: side, y: Odin.pt(13) - 1, width: ceil(size.width) + 2, height: ceil(size.height))
        scroll.contentSize = CGSize(width: text.frame.maxX + side, height: scroll.bounds.height)
    }
}

final class TableView: UIView, Sized {
    private let box = BorderedView(), scroll = UIScrollView(), head = UIView()
    private var cells: [[ProseText]] = []
    private var lines: [UIView] = []
    private var columns: [CGFloat] = [], rows: [CGFloat] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        box.layer.cornerRadius = Odin.pt(10)
        box.clipsToBounds = true
        head.backgroundColor = Odin.Ink.hover
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        addSubview(box)
        box.addSubview(scroll)
        scroll.addSubview(head)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(header: [AttributedString], rows body: [[AttributedString]]) {
        (cells.flatMap { $0 } as [UIView] + lines).forEach { $0.removeFromSuperview() }
        let count = header.count
        cells = ([header] + body).enumerated().map { index, row in
            (0 ..< count).map { column in
                let cell = ProseText()
                cell.attributedText = Prose.inline(column < row.count ? row[column] : "", size: 13, weight: index == 0 ? .semibold : .regular)
                scroll.addSubview(cell)
                return cell
            }
        }
        lines = body.map { _ in
            let line = UIView()
            line.backgroundColor = Odin.Ink.border
            scroll.addSubview(line)
            return line
        }
        columns = (0 ..< count).map { column in
            min(Odin.pt(200), cells.map { ceil($0[column].sizeThatFits(CGSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude)).width) + 2 }.max() ?? 0)
        }
        rows = cells.map { row in (zip(row, columns).map { $0.height($1) }.max() ?? 0) + Odin.pt(14) }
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
