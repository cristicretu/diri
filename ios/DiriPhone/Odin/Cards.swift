import UIKit

/// What the agent is waiting for, docked on top of the composer.
@MainActor
class CardView: UIView, Sized {
    var onResize: () -> Void = {}
    /// What the screen has above the composer, for the card and the chat behind it.
    var room = CGFloat.greatestFiniteMagnitude { didSet { if room != oldValue { setNeedsLayout() } } }
    fileprivate let box = BorderedView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        box.backgroundColor = Odin.Ink.surface2
        box.layer.cornerRadius = Odin.pt(12)
        addSubview(box)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// One answer is enough: the card waits for the Mac after the first tap.
    fileprivate func answered(_ moment: Haptics.Moment = .yes) {
        isUserInteractionEnabled = false
        Haptics.play(moment)
        Odin.animate(0.15) { self.alpha = 0.5 }
    }

    func height(_ width: CGFloat) -> CGFloat { arrange(width, apply: false) }
    fileprivate func arrange(_ width: CGFloat, apply: Bool) -> CGFloat { 0 }

    override func layoutSubviews() {
        super.layoutSubviews()
        box.frame = bounds
        _ = arrange(bounds.width, apply: true)
    }

    fileprivate static func pill(_ title: String, _ style: PillStyle) -> OdinButton {
        let button = OdinButton()
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = Odin.font(12.5, .medium)
        button.titleLabel?.lineBreakMode = .byTruncatingTail
        button.setTitleColor(style == .primary ? Odin.Ink.onPrimary : Odin.Ink.text, for: .normal)
        switch style {
        case .plain: break
        case .outlined: button.fill = Odin.Ink.hover
        case .primary: button.fill = Odin.Ink.primary
        }
        return button
    }

    fileprivate enum PillStyle { case plain, outlined, primary }

    fileprivate static func width(_ button: UIButton) -> CGFloat {
        ceil(button.titleLabel?.intrinsicContentSize.width ?? 0) + Odin.pt(24)
    }
}

final class ApprovalCard: CardView {
    private let title = UILabel(Odin.font(12, .medium), Odin.Ink.secondary), count = UILabel(Odin.font(12), Odin.Ink.muted)
    private let command = UITextView(), reason = UILabel(Odin.font(12.5), Odin.Ink.muted, lines: 0)
    private let previewPath = UILabel(Odin.mono(11.5), Odin.Ink.muted)
    private let previewBox = BorderedView()
    private let previewText = UITextView()
    private let deny = CardView.pill("Deny", .plain), allow = CardView.pill("Allow once", .primary)
    private var always: OdinButton?
    private let rawPreview: String?

    init(_ approval: ApprovalRequest, waiting: Int, onDecide: @escaping (ApprovalDecision) -> Void) {
        self.rawPreview = approval.preview
        super.init(frame: .zero)
        accessibilityIdentifier = "approval-card"
        title.text = approval.title
        count.text = waiting > 1 ? "1 of \(waiting)" : nil
        command.text = approval.detail
        command.isHidden = approval.detail?.isEmpty != false
        command.font = Odin.mono(12.5)
        command.textColor = Odin.Ink.text
        command.backgroundColor = .clear
        command.isEditable = false
        command.textContainerInset = .zero
        command.textContainer.lineFragmentPadding = 0

        let path = approval.previewPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let showPath = path.map { !$0.isEmpty && $0 != approval.detail } ?? false
        previewPath.text = showPath ? path : nil
        previewPath.isHidden = !showPath
        previewPath.lineBreakMode = .byTruncatingMiddle

        let hasPreview = approval.preview?.isEmpty == false
        previewBox.isHidden = !hasPreview
        previewBox.backgroundColor = Odin.Ink.surface1
        previewBox.layer.cornerRadius = Odin.pt(8)
        previewText.backgroundColor = .clear
        previewText.isEditable = false
        previewText.textContainerInset = UIEdgeInsets(top: Odin.pt(8), left: Odin.pt(10), bottom: Odin.pt(8), right: Odin.pt(10))
        previewText.textContainer.lineFragmentPadding = 0
        previewText.accessibilityIdentifier = "approval-preview"
        if let preview = approval.preview, !preview.isEmpty {
            previewText.attributedText = Self.styledPreview(preview)
        }
        previewBox.addSubview(previewText)

        reason.text = approval.reason
        reason.isHidden = approval.reason?.isEmpty != false
        if let rule = approval.ruleLabel {
            // Odin sends the whole label, "Always allow pnpm test …".
            always = CardView.pill(rule.lowercased().hasPrefix("always") ? rule : "Always allow \(rule)", .outlined)
            always?.accessibilityIdentifier = "always"
        }
        deny.accessibilityIdentifier = "deny"
        allow.accessibilityIdentifier = "allow"
        let choices: [(OdinButton?, ApprovalDecision)] = [(deny, .deny), (always, .always), (allow, .allow)]
        for (button, decision) in choices {
            button?.onTap = { [weak self] in self?.answered(decision == .deny ? .stop : .yes); onDecide(decision) }
        }
        for view in [title, count, command, previewPath, previewBox, reason, deny, always, allow].compactMap({ $0 as UIView? }) {
            box.addSubview(view)
        }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if let rawPreview, !rawPreview.isEmpty {
            previewText.attributedText = Self.styledPreview(rawPreview)
        }
    }

    private static func styledPreview(_ raw: String) -> NSAttributedString {
        let lines = raw.components(separatedBy: "\n")
        let looksLikeDiff = lines.contains {
            $0.hasPrefix("+") || $0.hasPrefix("-") || $0.hasPrefix("@@")
        }
        let font = Odin.mono(11.5)
        let out = NSMutableAttributedString()
        let style = NSMutableParagraphStyle()
        style.lineSpacing = Odin.pt(1.5)
        for (index, line) in lines.enumerated() {
            if index > 0 { out.append(NSAttributedString(string: "\n")) }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: Odin.Ink.text,
                .paragraphStyle: style,
            ]
            if looksLikeDiff {
                if line.hasPrefix("+") && !line.hasPrefix("+++") {
                    attrs[.foregroundColor] = UIColor(Tokens.Ink.added)
                    attrs[.backgroundColor] = UIColor(Tokens.Ink.added).withAlphaComponent(0.09)
                } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                    attrs[.foregroundColor] = UIColor(Tokens.Ink.removed)
                    attrs[.backgroundColor] = UIColor(Tokens.Ink.removed).withAlphaComponent(0.09)
                } else if line.hasPrefix("@@") || line.hasPrefix("---") || line.hasPrefix("+++") {
                    attrs[.foregroundColor] = Odin.Ink.muted
                }
            }
            out.append(NSAttributedString(string: line, attributes: attrs))
        }
        return out
    }

    override fileprivate func arrange(_ width: CGFloat, apply: Bool) -> CGFloat {
        let side = Odin.pt(14), inner = width - side * 2
        var y = Odin.pt(12)
        let line = ceil(title.font.lineHeight)
        if apply {
            count.sizeToFit()
            count.frame = CGRect(x: width - side - count.bounds.width, y: y, width: count.bounds.width, height: line)
            title.frame = CGRect(x: side, y: y, width: count.frame.minX - side * 1.5, height: line)
        }
        y += line
        if !command.isHidden {
            y += Odin.pt(6)
            let natural = ceil(command.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            let height = min(natural, Odin.pt(110))
            if apply {
                command.frame = CGRect(x: side, y: y, width: inner, height: height)
                command.isScrollEnabled = natural > height
            }
            y += height
        }
        if !previewPath.isHidden {
            y += Odin.pt(6)
            let pathLine = ceil(previewPath.font.lineHeight)
            if apply { previewPath.frame = CGRect(x: side, y: y, width: inner, height: pathLine) }
            y += pathLine
        }
        if !previewBox.isHidden {
            y += Odin.pt(previewPath.isHidden ? 8 : 4)
            let natural = ceil(previewText.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            let height = min(max(natural, Odin.pt(32)), Odin.pt(144))
            if apply {
                previewBox.frame = CGRect(x: side, y: y, width: inner, height: height)
                previewText.frame = previewBox.bounds
                previewText.isScrollEnabled = natural > height
            }
            y += height
        }
        if !reason.isHidden {
            y += Odin.pt(6)
            let height = ceil(reason.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            if apply { reason.frame = CGRect(x: side, y: y, width: inner, height: height) }
            y += height
        }
        y += Odin.pt(12)
        // The desktop's 28 pt buttons, a little taller for a thumb.
        let tall = Odin.pt(33), gap = Odin.pt(6), edge = Odin.pt(10)
        let allowWidth = Self.width(allow), denyWidth = Self.width(deny)
        let room = width - edge * 2 - allowWidth - denyWidth - gap * 2
        // A long rule gets its own line instead of being cut off.
        let stacked = always.map { Self.width($0) > room } ?? false
        if let always, stacked {
            if apply { always.frame = CGRect(x: edge, y: y, width: width - edge * 2, height: tall) }
            y += tall + gap
        }
        if apply {
            allow.frame = CGRect(x: width - edge - allowWidth, y: y, width: allowWidth, height: tall)
            var right = allow.frame.minX - gap
            if let always, !stacked {
                let size = Self.width(always)
                always.frame = CGRect(x: right - size, y: y, width: size, height: tall)
                right = always.frame.minX - gap
            }
            deny.frame = CGRect(x: right - denyWidth, y: y, width: denyWidth, height: tall)
        }
        return y + tall + edge
    }
}

final class QuestionCard: CardView {
    typealias Answer = (question: String, labels: [String], text: String?)

    /// How far someone got with the questions. The chat keeps it while it is away.
    struct Progress: Equatable {
        var step = 0
        var picked: [Int: Set<String>] = [:]
        /// Answers sent from the composer.
        var own: [Int: String] = [:]
        /// The composer's text for each question: words not sent yet, or a sent answer shown again.
        var typed: [Int: String] = [:]
        /// The composer's text is the card's: it was empty since the card came. Text that was
        /// there before is the person's, and the card leaves it alone.
        var holds = false
        /// Typed after a pick, while the card waits to move on: it is for the next question.
        var carry: String?

        /// What the composer shows while it holds the card's text.
        var box: String { carry ?? typed[step] ?? "" }

        /// Words typed for questions that were answered with a pick: never sent, so given back.
        var unsent: String {
            let kept = typed.keys.sorted().filter { own[$0] == nil }.compactMap { typed[$0] } + [carry ?? ""]
            return kept.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        }

        /// The composer changed.
        mutating func edit(_ text: String) {
            guard holds else { holds = text.isEmpty; return }
            if carry != nil { carry = text; return }
            typed[step] = text
            // Emptied: an answer nobody can see is never sent.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { own[step] = nil }
        }

        mutating func move(to next: Int) {
            if let text = typed[step]?.trimmingCharacters(in: .whitespacesAndNewlines), text.isEmpty || text == own[step] { typed[step] = nil }
            step = next
            if holds, typed[step] == nil { typed[step] = own[step] }
            if let carry {
                let text = (typed[step] ?? "") + carry
                typed[step] = text.isEmpty ? nil : text
                self.carry = nil
            }
        }

        /// The person's words answer the question on screen.
        mutating func answer(_ words: String) {
            own[step] = words
            picked[step] = []
            typed[step] = nil
            carry = nil
            holds = true
        }

        /// Next on a multiple-choice question: the words in the composer are part of the answer,
        /// under what they quote. An answer shown again is replaced by them; new words follow the picks.
        mutating func commit(_ words: String, picks: [String], quotes: [ChatQuote] = []) {
            let answer = own[step] == nil ? (picks + [words]).filter { !$0.isEmpty }.joined(separator: ", ") : words
            own[step] = Quotes.compose(quotes, answer)
            picked[step] = []
            typed[step] = nil
            carry = nil
        }

        /// A picked option replaces a typed answer, and takes it out of the composer. A single
        /// choice moves on: words not sent stay with this question, and what is typed from now on
        /// is for the next.
        mutating func pick(_ label: String, many: Bool) {
            if own.removeValue(forKey: step) != nil, holds { typed[step] = nil }
            if many { picked[step, default: []].formSymmetricDifference([label]) } else { picked[step] = [label] }
            if !many, holds, carry == nil { carry = "" }
        }
    }

    private let ask: AgentAsk
    private let onAnswer: ([Answer]) -> Void
    private let header = UILabel(Odin.font(11.5, .medium), Odin.Ink.muted), question = UILabel(Odin.font(13.5), Odin.Ink.text, lines: 0)
    private let close = OdinButton(.close, 13, label: "Dismiss")
    private let back = CardView.pill("Back", .plain), onward = CardView.pill("Next", .primary)
    private let list = OptionList()
    private var options: [OptionRow] = []
    private(set) var progress: Progress { didSet { if progress != oldValue { onChange(progress) } } }
    var onChange: (Progress) -> Void = { _ in }
    /// What the composer quotes. Next sends it with the words.
    var quotes: [ChatQuote] = [] { didSet { if quotes != oldValue { refresh() } } }
    /// The quotes went with an answer.
    var onQuotesTaken: () -> Void = {}

    init(_ ask: AgentAsk, progress: Progress = Progress(), onAnswer: @escaping ([Answer]) -> Void, onClose: (() -> Void)?) {
        self.ask = ask
        self.onAnswer = onAnswer
        self.progress = progress
        self.progress.step = min(max(0, progress.step), max(0, ask.questions.count - 1))
        super.init(frame: .zero)
        close.isHidden = onClose == nil
        close.reach = 8
        close.tintColor = Odin.Ink.muted
        close.onTap = { [weak self] in self?.answered(.light); onClose?() }
        back.onTap = { [weak self] in Haptics.play(.pick); self?.go(-1) }
        onward.onTap = { [weak self] in self?.forward() }
        onward.accessibilityIdentifier = "question-next"
        for view in [list, header, question, close, back, onward] as [UIView] { box.addSubview(view) }
        show()
    }

    private var step: Int { progress.step }
    private var current: AgentAsk.Question { ask.questions[step] }
    private var many: Bool { current.multiSelect == true }
    /// Words in the composer that Next would send as the answer. Empty when it only quotes.
    private var words: String? {
        guard progress.holds else { return nil }
        let words = progress.box.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty && quotes.isEmpty ? nil : words
    }

    private func show() {
        let place = ask.questions.count > 1 ? "\(step + 1) of \(ask.questions.count)" : nil
        header.text = [current.header, place].compactMap { $0 }.joined(separator: " · ")
        question.text = current.question
        list.contentOffset = .zero
        options.forEach { $0.removeFromSuperview() }
        options = current.options.map { option in
            let row = OptionRow(option, many: many)
            row.chosen = progress.picked[step]?.contains(option.label) == true
            row.onTap = { [weak self] in self?.pick(option.label) }
            list.addSubview(row)
            return row
        }
        list.awaited = options.first(where: \.chosen)
        refresh()
    }

    private func refresh() {
        back.isHidden = step == 0
        onward.isHidden = !many
        onward.setTitle(step + 1 < ask.questions.count ? "Next" : "Submit", for: .normal)
        let picks = !(progress.picked[step] ?? []).isEmpty
        onward.isEnabled = picks || words != nil || (!progress.holds && progress.own[step] != nil)
        setNeedsLayout()
    }

    private func pick(_ label: String) {
        // The last single choice is the answer itself, felt as one.
        if many || step + 1 < ask.questions.count { Haptics.play(.pick) }
        progress.pick(label, many: many)
        for (row, option) in zip(options, current.options) { row.chosen = progress.picked[step]?.contains(option.label) == true }
        refresh()
        guard !many else { return }
        isUserInteractionEnabled = false
        Task {
            // Long enough to see what was picked.
            try? await Task.sleep(for: .milliseconds(200))
            isUserInteractionEnabled = true
            go(1)
        }
    }

    /// Next and Submit send the words in the composer too, edits and quotes included.
    private func forward() {
        if let words {
            if step + 1 < ask.questions.count { Haptics.play(.pick) }
            progress.commit(words, picks: current.options.map(\.label).filter { progress.picked[step]?.contains($0) == true }, quotes: quotes)
            if !quotes.isEmpty {
                quotes = []
                onQuotesTaken()
            }
        }
        go(1)
    }

    private func go(_ by: Int) {
        if step + by >= ask.questions.count {
            answered()
            onAnswer(collect())
            return
        }
        progress.move(to: max(0, step + by))
        show()
        onResize()
        UIAccessibility.post(notification: .announcement, argument: [header.text, question.text].compactMap { $0 }.joined(separator: ". "))
    }

    private func collect() -> [Answer] {
        ask.questions.enumerated().map { index, question in
            (question.question, question.options.map(\.label).filter { progress.picked[index]?.contains($0) == true }, progress.own[index])
        }
    }

    /// The person's own words answer the question on screen; the card moves to
    /// the next one, or sends them all after the last.
    func send(_ words: String) {
        if step + 1 < ask.questions.count { Haptics.play(.pick) }
        progress.answer(words)
        go(1)
    }

    /// What the composer holds for this card, as the person edits it.
    func edit(_ text: String) {
        progress.edit(text)
        refresh()
    }

    /// The composer has the person's own words again; what the card had stays with its question.
    func letGo() {
        progress.holds = false
        refresh()
    }

    /// The answers did not reach the Mac: the card is open again, with the words that were sent.
    func reopen() {
        isUserInteractionEnabled = true
        alpha = 1
        if progress.carry?.isEmpty == true { progress.carry = nil }
        if progress.holds, progress.carry == nil, progress.typed[step] == nil { progress.typed[step] = progress.own[step] }
        refresh()
    }

    /// The whole card when it takes at most 60% of the room, as on the desktop;
    /// past that the options scroll. A question that leaves no room for a few
    /// lines of them scrolls too.
    static func fit(head: CGFloat, question: CGFloat, options: CGFloat, foot: CGFloat, room: CGFloat) -> (height: CGFloat, questionScrolls: Bool) {
        let share = room * 0.6, few = Odin.pt(60)
        let full = head + question + options + foot
        if full <= share { return (full, false) }
        let least = head + question + min(options, few) + foot
        if least <= room { return (max(share, least), false) }
        // Text this tall gets what room there is, for an option to show under the question.
        return (max(share, min(head + min(question + options, few * 2) + foot, max(room, head + few + foot))), true)
    }

    override fileprivate func arrange(_ width: CGFloat, apply: Bool) -> CGFloat {
        let side = Odin.pt(14), reach = Odin.pt(26)
        var y = Odin.pt(12)
        let line = header.text?.isEmpty == false ? ceil(header.font.lineHeight) : 0
        if apply {
            close.frame = CGRect(x: width - reach - Odin.pt(8), y: Odin.pt(6), width: reach, height: reach)
            header.frame = CGRect(x: side, y: y, width: close.frame.minX - side, height: line)
        }
        if line > 0 { y += line + Odin.pt(5) }
        let room = width - side * 2 - (line > 0 || close.isHidden ? 0 : Odin.pt(22))
        let asked = ceil(question.sizeThatFits(CGSize(width: room, height: .greatestFiniteMagnitude)).height) + Odin.pt(6)
        let heights = options.map { $0.height(width - Odin.pt(12)) }
        let tall = Odin.pt(33), edge = Odin.pt(10)
        let foot = many || step > 0 ? Odin.pt(6) + tall + edge : Odin.pt(6)
        let (height, scrolls) = Self.fit(head: y, question: asked, options: heights.reduce(0, +), foot: foot, room: self.room)
        guard apply else { return height }

        let holder: UIView = scrolls ? list : box
        if question.superview !== holder { holder.addSubview(question) }
        question.frame = CGRect(x: side, y: scrolls ? 0 : y, width: room, height: asked - Odin.pt(6))
        // Nothing scrolls under the close button.
        let top = scrolls ? max(y, close.isHidden ? 0 : close.frame.maxY) : y + asked
        list.place(options, heights, from: scrolls ? asked : 0, inset: Odin.pt(6), in: CGRect(x: 0, y: top, width: width, height: max(0, height - foot - top)))

        y = height - edge - tall
        let size = Self.width(onward)
        onward.frame = CGRect(x: width - edge - size, y: y, width: size, height: tall)
        let backSize = Self.width(back)
        back.frame = CGRect(x: (onward.isHidden ? width - edge : onward.frame.minX - Odin.pt(6)) - backSize, y: y, width: backSize, height: tall)
        return height
    }
}

/// The options of a question, which scroll when the card cannot hold them all.
/// Text dissolves at an edge that has more behind it.
private final class OptionList: UIScrollView {
    /// Comes into view with the next layout: the answer given before.
    var awaited: OptionRow?
    private let edges = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "question-options"
        contentInsetAdjustmentBehavior = .never
        withoutEdgeEffects()
        layer.mask = edges
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// A drag that starts on an option scrolls; a button would keep the touch.
    override func touchesShouldCancel(in view: UIView) -> Bool { true }

    func place(_ rows: [OptionRow], _ heights: [CGFloat], from start: CGFloat, inset: CGFloat, in space: CGRect) {
        // A new width rewraps the options, and the question moving in or out
        // shifts them; the one at the top stays there.
        let before = rows.first?.frame.minY ?? start
        let moved = space.width != frame.width || start != before
        let anchor = !moved || contentOffset.y <= 0 || contentOffset.y < before ? nil : ChatAnchor.find(rows.map { ($0.frame.minY, $0.frame.height) }, top: contentOffset.y)
        frame = space
        var y = start
        for (row, height) in zip(rows, heights) {
            row.frame = CGRect(x: inset, y: y, width: space.width - inset * 2, height: height)
            y += height
        }
        contentSize = CGSize(width: space.width, height: y)
        isScrollEnabled = y > space.height + 1
        if let anchor, anchor.index < rows.count { contentOffset.y = rows[anchor.index].frame.minY + anchor.fraction * rows[anchor.index].frame.height }
        // Part way through the question: no further than the first option.
        if moved, anchor == nil, contentOffset.y > start { contentOffset.y = start }
        // Set only when past the end: setting it stops a scroll under way.
        let end = max(0, y - space.height)
        if contentOffset.y > end, !isTracking { contentOffset.y = end }
        if let awaited { reveal(awaited, animated: false) }
        awaited = nil
    }

    /// Scrolls no further than it takes to see the whole row clear of the
    /// faded edges, or the start of one taller than the list.
    func reveal(_ row: UIView, animated: Bool) {
        let gap = min(Self.fade, max(0, (bounds.height - row.frame.height) / 2))
        let top = row.frame.minY - gap
        let y = row.frame.height > bounds.height ? row.frame.minY : min(max(contentOffset.y, row.frame.maxY + gap - bounds.height), top)
        setContentOffset(CGPoint(x: 0, y: min(max(0, y), max(0, contentSize.height - bounds.height))), animated: animated)
    }

    private static var fade: CGFloat { Odin.pt(22) }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.height > 0 else { return }
        let above = min(max(0, contentOffset.y / Self.fade), 1)
        let below = min(max(0, (contentSize.height - bounds.maxY) / Self.fade), 1)
        let share = min(Self.fade / bounds.height, 0.5)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edges.frame = bounds
        edges.locations = [0, share, 1 - share, 1] as [NSNumber]
        edges.colors = [1 - above, 1, 1, 1 - below].map { UIColor.black.withAlphaComponent($0).cgColor }
        CATransaction.commit()
    }
}

private final class OptionRow: OdinButton, Sized {
    private let mark = UIView(), dot = UIImageView(), name = UILabel(Odin.font(13), Odin.Ink.text, lines: 0)
    private let detail = UILabel(Odin.font(11.5), Odin.Ink.muted, lines: 0)
    private let many: Bool
    var chosen = false { didSet { paintMark() } }

    init(_ option: AgentAsk.Option, many: Bool) {
        self.many = many
        super.init(frame: .zero)
        radius = Odin.pt(9)
        name.text = option.label
        detail.text = option.description
        detail.isHidden = option.description?.isEmpty != false
        mark.layer.borderWidth = 1.5
        mark.layer.cornerRadius = many ? Odin.pt(4) : Odin.pt(7.5)
        for view in [mark, dot, name, detail] as [UIView] { view.isUserInteractionEnabled = false; addSubview(view) }
        dot.tintColor = Odin.Ink.onPrimary
        dot.contentMode = .center
        dot.image = many ? OdinIcon.check.image(11) : nil
        accessibilityLabel = [option.label, option.description].compactMap { $0 }.joined(separator: ", ")
        paintMark()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func paintMark() {
        mark.backgroundColor = chosen ? Odin.Ink.primary : .clear
        mark.layer.borderColor = (chosen ? Odin.Ink.primary : Odin.Ink.borderStrong).resolvedColor(with: traitCollection).cgColor
        dot.isHidden = !chosen
        dot.backgroundColor = many ? .clear : Odin.Ink.onPrimary
        accessibilityTraits = chosen ? [.button, .selected] : .button
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        paintMark()
    }

    /// VoiceOver reads the options in order, seen or not.
    override func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        (superview as? OptionList)?.reveal(self, animated: true)
    }

    private var lead: CGFloat { Odin.pt(8 + 15 + 10) }

    func height(_ width: CGFloat) -> CGFloat {
        let room = CGSize(width: width - lead - Odin.pt(8), height: CGFloat.greatestFiniteMagnitude)
        let text = ceil(name.sizeThatFits(room).height) + (detail.isHidden ? 0 : ceil(detail.sizeThatFits(room).height) + Odin.pt(2))
        return max(Odin.pt(36), text + Odin.pt(14))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let room = CGSize(width: bounds.width - lead - Odin.pt(8), height: CGFloat.greatestFiniteMagnitude)
        let nameHeight = ceil(name.sizeThatFits(room).height), detailHeight = detail.isHidden ? 0 : ceil(detail.sizeThatFits(room).height)
        let total = nameHeight + (detail.isHidden ? 0 : detailHeight + Odin.pt(2))
        let top = (bounds.height - total) / 2, side = Odin.pt(15)
        name.frame = CGRect(x: lead, y: top, width: room.width, height: nameHeight)
        detail.frame = CGRect(x: lead, y: name.frame.maxY + Odin.pt(2), width: room.width, height: detailHeight)
        mark.frame = CGRect(x: Odin.pt(8), y: top + (ceil(name.font.lineHeight) - side) / 2, width: side, height: side)
        if many {
            dot.frame = mark.frame
        } else {
            dot.frame = mark.frame.insetBy(dx: Odin.pt(5), dy: Odin.pt(5))
            dot.layer.cornerRadius = dot.bounds.width / 2
        }
    }
}

/// Proposed plan from ExitPlanMode, docked above the composer with full-view expansion.
final class PlanCard: CardView {
    private let title = UILabel(Odin.font(12, .medium), Odin.Ink.secondary)
    private let expand = OdinButton()
    private let body = UITextView()
    private let bodyFade = CAGradientLayer()
    private let dismissButton = CardView.pill("Dismiss", .plain)
    private let approveButton = CardView.pill("Approve plan", .primary)

    private let isLive: Bool

    init(_ plan: String, live: Bool = false, onExpand: @escaping () -> Void, onApprove: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        isLive = live
        super.init(frame: .zero)
        accessibilityIdentifier = "plan-card"
        title.text = live ? "Writing plan" : "Plan"
        expand.setTitle("Expand", for: .normal)
        expand.titleLabel?.font = Odin.font(12, .medium)
        expand.setTitleColor(Odin.Ink.muted, for: .normal)
        expand.pressedFill = .clear
        expand.reach = 8
        expand.accessibilityIdentifier = "plan-expand"
        expand.onTap = onExpand

        body.attributedText = Prose.string(MarkdownBlock.parse(plan))
        body.backgroundColor = .clear
        body.isEditable = false
        body.textContainerInset = UIEdgeInsets(top: 0, left: 0, bottom: Odin.pt(14), right: 0)
        body.textContainer.lineFragmentPadding = 0
        body.showsVerticalScrollIndicator = true

        dismissButton.accessibilityIdentifier = "plan-dismiss"
        approveButton.accessibilityIdentifier = "plan-approve"
        dismissButton.isHidden = live
        approveButton.isHidden = live
        dismissButton.onTap = { [weak self] in self?.answered(.light); onDismiss() }
        approveButton.onTap = { [weak self] in self?.answered(.yes); onApprove() }

        for view in [title, expand, body, dismissButton, approveButton] as [UIView] { box.addSubview(view) }
        box.layer.addSublayer(bodyFade)
        paintFade()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        paintFade()
    }

    private func paintFade() {
        let color = Odin.Ink.surface2.resolvedColor(with: traitCollection)
        bodyFade.colors = [color.withAlphaComponent(0).cgColor, color.cgColor]
    }

    override fileprivate func arrange(_ width: CGFloat, apply: Bool) -> CGFloat {
        let side = Odin.pt(14), inner = width - side * 2
        var y = Odin.pt(12)
        let line = ceil(title.font.lineHeight)
        if apply {
            let expandWidth = ceil(expand.titleLabel?.intrinsicContentSize.width ?? 0) + Odin.pt(8)
            expand.frame = CGRect(x: width - side - expandWidth, y: y - Odin.pt(2), width: expandWidth, height: line + Odin.pt(4))
            title.frame = CGRect(x: side, y: y, width: expand.frame.minX - side * 1.5, height: line)
        }
        y += line + Odin.pt(8)
        let natural = ceil(body.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        let bodyHeight = min(max(natural, Odin.pt(36)), Odin.pt(148))
        if apply {
            body.frame = CGRect(x: side, y: y, width: inner, height: bodyHeight)
            let clipped = natural > bodyHeight
            body.isScrollEnabled = clipped
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bodyFade.isHidden = !clipped
            let fadeHeight = Odin.pt(22)
            bodyFade.frame = CGRect(x: side, y: body.frame.maxY - fadeHeight, width: inner, height: fadeHeight)
            CATransaction.commit()
        }
        if isLive { return y + bodyHeight + Odin.pt(12) }
        y += bodyHeight + Odin.pt(12)
        let tall = Odin.pt(33), gap = Odin.pt(6), edge = Odin.pt(10)
        let approveWidth = Self.width(approveButton), dismissWidth = Self.width(dismissButton)
        if apply {
            approveButton.frame = CGRect(x: width - edge - approveWidth, y: y, width: approveWidth, height: tall)
            dismissButton.frame = CGRect(x: approveButton.frame.minX - gap - dismissWidth, y: y, width: dismissWidth, height: tall)
        }
        return y + tall + edge
    }
}

/// The agent is signed out, so its last turn failed: sign in, then try again.
final class SignInCard: CardView {
    private let title = UILabel(Odin.font(12, .medium), Odin.Ink.secondary, lines: 0)
    private let retry: OdinButton, signIn: OdinButton?

    init(_ agent: String, signedIn: Bool, onSignIn: @escaping () -> Void, onRetry: @escaping () -> Void) {
        retry = CardView.pill("Retry", signedIn ? .primary : .plain)
        signIn = signedIn ? nil : CardView.pill("Sign in to \(agent)", .primary)
        super.init(frame: .zero)
        accessibilityIdentifier = "sign-in-card"
        title.text = signedIn ? "Signed in to \(agent)" : "\(agent) is signed out on your Mac"
        retry.accessibilityIdentifier = "sign-in-retry"
        signIn?.accessibilityIdentifier = "sign-in"
        retry.onTap = { [weak self] in self?.answered(.send); onRetry() }
        signIn?.onTap = { Haptics.play(.light); onSignIn() }
        for view in [title, retry, signIn].compactMap({ $0 as UIView? }) { box.addSubview(view) }
    }

    override fileprivate func arrange(_ width: CGFloat, apply: Bool) -> CGFloat {
        let side = Odin.pt(14), tall = Odin.pt(33), gap = Odin.pt(6), edge = Odin.pt(10)
        var y = Odin.pt(12)
        let words = ceil(title.sizeThatFits(CGSize(width: width - side * 2, height: .greatestFiniteMagnitude)).height)
        if apply { title.frame = CGRect(x: side, y: y, width: width - side * 2, height: words) }
        y += words + Odin.pt(10)
        if apply {
            var right = width - edge
            for button in [signIn, retry].compactMap(\.self) {
                let wide = min(Self.width(button), right - edge)
                button.frame = CGRect(x: right - wide, y: y, width: wide, height: tall)
                right = button.frame.minX - gap
            }
        }
        return y + tall + edge
    }
}

/// Live task checklist docked quietly above the composer.
@MainActor
final class TodoBar: UIView, Sized {
    var onResize: () -> Void = {}
    private(set) var expanded = false

    private let box = BorderedView()
    private let headButton = OdinButton()
    private let headMark = UIImageView()
    private let headDot = UIView()
    private let headTitle = UILabel(Odin.font(12.5), Odin.Ink.secondary)
    private let countLabel = UILabel()
    private let chevron = UIImageView()
    private let divider = UIView()
    private let scroll = UIScrollView()
    private var rowViews: [(mark: UIImageView, dot: UIView, label: UILabel)] = []
    private var items: [ChatTodo] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "todo-bar"
        box.backgroundColor = Odin.Ink.surface2
        box.layer.cornerRadius = Odin.pt(10)
        addSubview(box)

        headButton.radius = Odin.pt(9)
        headButton.accessibilityIdentifier = "todo-toggle"
        headButton.onTap = { [weak self] in
            guard let self else { return }
            Haptics.play(.pick)
            expanded.toggle()
            refreshHeader()
            setNeedsLayout()
            onResize()
        }
        headMark.contentMode = .center
        headMark.isUserInteractionEnabled = false
        headDot.isUserInteractionEnabled = false
        headTitle.isUserInteractionEnabled = false
        headTitle.lineBreakMode = .byTruncatingTail
        countLabel.isUserInteractionEnabled = false
        countLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 11.5 * Odin.scale, weight: .regular)
        countLabel.textColor = Odin.Ink.muted
        chevron.isUserInteractionEnabled = false
        chevron.contentMode = .center
        chevron.tintColor = Odin.Ink.muted
        divider.backgroundColor = Odin.Ink.border
        scroll.showsVerticalScrollIndicator = false
        scroll.withoutEdgeEffects()

        for v in [headButton, headMark, headDot, headTitle, countLabel, chevron, divider, scroll] as [UIView] {
            box.addSubview(v)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ todos: [ChatTodo]) {
        guard todos != items else { return }
        items = todos
        while rowViews.count < todos.count {
            let mark = UIImageView()
            mark.contentMode = .center
            let dot = UIView()
            let label = UILabel(Odin.font(12.5), Odin.Ink.secondary)
            label.lineBreakMode = .byTruncatingTail
            [mark, dot, label].forEach { scroll.addSubview($0) }
            rowViews.append((mark, dot, label))
        }
        while rowViews.count > todos.count {
            let row = rowViews.removeLast()
            [row.mark, row.dot, row.label].forEach { $0.removeFromSuperview() }
        }
        for (index, todo) in todos.enumerated() {
            let row = rowViews[index]
            row.label.text = todo.displayLabel
            if todo.isCompleted {
                row.mark.image = OdinIcon.check.image(11)
                row.mark.tintColor = UIColor(Tokens.Ink.added)
                row.mark.isHidden = false
                row.dot.isHidden = true
                row.label.textColor = Odin.Ink.muted
            } else if todo.isInProgress {
                row.mark.isHidden = true
                row.dot.isHidden = false
                row.dot.backgroundColor = Odin.Ink.running
                row.dot.layer.borderWidth = 0
                row.label.textColor = Odin.Ink.text
            } else {
                row.mark.isHidden = true
                row.dot.isHidden = false
                row.dot.backgroundColor = .clear
                row.dot.layer.borderWidth = 1.25
                row.dot.layer.borderColor = Odin.Ink.muted.resolvedColor(with: traitCollection).cgColor
                row.label.textColor = Odin.Ink.secondary
            }
        }
        refreshHeader()
        setNeedsLayout()
    }

    func collapse() {
        guard expanded else { return }
        expanded = false
        refreshHeader()
        setNeedsLayout()
    }

    private func refreshHeader() {
        let done = items.count(where: \.isCompleted)
        let active = items.first(where: \.isInProgress)?.displayLabel
        let allDone = !items.isEmpty && done == items.count
        if allDone {
            headMark.image = OdinIcon.check.image(11.5)
            headMark.tintColor = UIColor(Tokens.Ink.added)
            headMark.isHidden = false
            headDot.isHidden = true
        } else if active != nil {
            headMark.isHidden = true
            headDot.isHidden = false
            headDot.backgroundColor = Odin.Ink.running
            headDot.layer.borderWidth = 0
        } else {
            headMark.isHidden = true
            headDot.isHidden = false
            headDot.backgroundColor = .clear
            headDot.layer.borderWidth = 1.25
            headDot.layer.borderColor = Odin.Ink.muted.resolvedColor(with: traitCollection).cgColor
        }
        headTitle.text = (!expanded ? active : nil) ?? "Tasks"
        headTitle.textColor = (!expanded && active != nil) ? Odin.Ink.text : Odin.Ink.secondary
        countLabel.text = "\(done)/\(items.count)"
        chevron.image = (expanded ? OdinIcon.chevronDown : OdinIcon.chevronUp).image(10.5)
        divider.isHidden = !expanded
        scroll.isHidden = !expanded
        headButton.accessibilityLabel = "\(headTitle.text ?? "Tasks"), \(done) of \(items.count) completed"
        headButton.accessibilityValue = expanded ? "Expanded" : "Collapsed"
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        for (index, todo) in items.enumerated() where !todo.isCompleted && !todo.isInProgress {
            rowViews[index].dot.layer.borderColor = Odin.Ink.muted.resolvedColor(with: traitCollection).cgColor
        }
        refreshHeader()
    }

    private var headHeight: CGFloat { Odin.pt(32) }
    private var rowHeight: CGFloat { Odin.pt(25) }
    private var maxListHeight: CGFloat { Odin.pt(164) }

    func height(_ width: CGFloat) -> CGFloat {
        guard !items.isEmpty else { return 0 }
        guard expanded else { return headHeight }
        let listHeight = min(maxListHeight, CGFloat(items.count) * rowHeight)
        return headHeight + 1 + Odin.pt(6) + listHeight + Odin.pt(6)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        box.frame = bounds
        let w = bounds.width, h = headHeight
        headButton.frame = CGRect(x: 1, y: 1, width: max(0, w - 2), height: max(0, h - 2))
        let midY = h / 2, markX = Odin.pt(15)
        let dotSide = Odin.pt(7)
        headMark.frame = CGRect(x: markX - Odin.pt(6), y: midY - Odin.pt(6), width: Odin.pt(12), height: Odin.pt(12))
        headDot.frame = CGRect(x: markX - dotSide / 2, y: midY - dotSide / 2, width: dotSide, height: dotSide)
        headDot.layer.cornerRadius = dotSide / 2

        let chevSize = Odin.pt(12)
        chevron.frame = CGRect(x: w - Odin.pt(12) - chevSize, y: midY - chevSize / 2, width: chevSize, height: chevSize)
        countLabel.sizeToFit()
        let countW = ceil(countLabel.bounds.width)
        countLabel.frame = CGRect(x: chevron.frame.minX - Odin.pt(8) - countW, y: 0, width: countW, height: h)
        let titleX = Odin.pt(28)
        headTitle.frame = CGRect(x: titleX, y: 0, width: max(0, countLabel.frame.minX - titleX - Odin.pt(8)), height: h)

        guard expanded else { return }
        divider.frame = CGRect(x: 1, y: h, width: max(0, w - 2), height: 1)
        let total = CGFloat(items.count) * rowHeight
        let listH = min(maxListHeight, total)
        scroll.frame = CGRect(x: 0, y: h + 1 + Odin.pt(6), width: w, height: listH)
        scroll.contentSize = CGSize(width: w, height: total)
        scroll.isScrollEnabled = total > listH
        for (index, row) in rowViews.enumerated() {
            let ry = CGFloat(index) * rowHeight
            let rmid = ry + rowHeight / 2
            row.mark.frame = CGRect(x: markX - Odin.pt(6), y: rmid - Odin.pt(6), width: Odin.pt(12), height: Odin.pt(12))
            row.dot.frame = CGRect(x: markX - dotSide / 2, y: rmid - dotSide / 2, width: dotSide, height: dotSide)
            row.dot.layer.cornerRadius = dotSide / 2
            row.label.frame = CGRect(x: titleX, y: ry, width: max(0, w - titleX - Odin.pt(12)), height: rowHeight)
        }
    }
}
