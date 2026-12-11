import UIKit

/// What the agent is waiting for, docked on top of the composer.
@MainActor
class CardView: UIView, Sized {
    var onResize: () -> Void = {}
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
    private let deny = CardView.pill("Deny", .plain), allow = CardView.pill("Allow once", .primary)
    private var always: OdinButton?

    init(_ approval: ApprovalRequest, waiting: Int, onDecide: @escaping (ApprovalDecision) -> Void) {
        super.init(frame: .zero)
        title.text = approval.title
        count.text = waiting > 1 ? "1 of \(waiting)" : nil
        command.text = approval.detail
        command.isHidden = approval.detail == nil
        command.font = Odin.mono(12.5)
        command.textColor = Odin.Ink.text
        command.backgroundColor = .clear
        command.isEditable = false
        command.textContainerInset = .zero
        command.textContainer.lineFragmentPadding = 0
        reason.text = approval.reason
        reason.isHidden = approval.reason == nil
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
        for view in [title, count, command, reason, deny, always, allow].compactMap({ $0 as UIView? }) { box.addSubview(view) }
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
            let height = min(natural, Odin.pt(130))
            if apply {
                command.frame = CGRect(x: side, y: y, width: inner, height: height)
                command.isScrollEnabled = natural > height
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

    private let ask: AgentAsk
    private let onAnswer: ([Answer]) -> Void
    private let header = UILabel(Odin.font(11.5, .medium), Odin.Ink.muted), question = UILabel(Odin.font(13.5), Odin.Ink.text, lines: 0)
    private let close = OdinButton(.close, 13, label: "Dismiss")
    private let back = CardView.pill("Back", .plain), onward = CardView.pill("Next", .primary)
    private var options: [OptionRow] = []
    private var step = 0
    private var picked: [Int: Set<String>] = [:]
    private var own: [Int: String] = [:]

    init(_ ask: AgentAsk, onAnswer: @escaping ([Answer]) -> Void, onClose: (() -> Void)?) {
        self.ask = ask
        self.onAnswer = onAnswer
        super.init(frame: .zero)
        close.isHidden = onClose == nil
        close.reach = 8
        close.tintColor = Odin.Ink.muted
        close.onTap = { [weak self] in self?.answered(.light); onClose?() }
        back.onTap = { [weak self] in Haptics.play(.pick); self?.go(-1) }
        onward.onTap = { [weak self] in self?.go(1) }
        onward.accessibilityIdentifier = "question-next"
        for view in [header, question, close, back, onward] as [UIView] { box.addSubview(view) }
        show()
    }

    private var current: AgentAsk.Question { ask.questions[step] }
    private var many: Bool { current.multiSelect == true }

    private func show() {
        let place = ask.questions.count > 1 ? "\(step + 1) of \(ask.questions.count)" : nil
        header.text = [current.header, place].compactMap { $0 }.joined(separator: " · ")
        question.text = current.question
        options.forEach { $0.removeFromSuperview() }
        options = current.options.map { option in
            let row = OptionRow(option, many: many)
            row.chosen = picked[step]?.contains(option.label) == true
            row.onTap = { [weak self] in self?.pick(option.label) }
            box.addSubview(row)
            return row
        }
        refresh()
    }

    private func refresh() {
        back.isHidden = step == 0
        onward.isHidden = !many
        onward.setTitle(step + 1 < ask.questions.count ? "Next" : "Submit", for: .normal)
        onward.isEnabled = !(picked[step] ?? []).isEmpty
        setNeedsLayout()
    }

    private func pick(_ label: String) {
        // The last single choice is the answer itself, felt as one.
        if many || step + 1 < ask.questions.count { Haptics.play(.pick) }
        if many { picked[step, default: []].formSymmetricDifference([label]) } else { picked[step] = [label] }
        for (row, option) in zip(options, current.options) { row.chosen = picked[step]?.contains(option.label) == true }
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

    private func go(_ by: Int) {
        if step + by >= ask.questions.count {
            answered()
            onAnswer(collect())
            return
        }
        step = max(0, step + by)
        show()
        onResize()
    }

    private func collect() -> [Answer] {
        ask.questions.enumerated().map { index, question in
            (question.question, question.options.map(\.label).filter { picked[index]?.contains($0) == true }, own[index])
        }
    }

    /// The person's own words answer the question on screen.
    func answers(own words: String) -> [Answer] {
        own[step] = words
        picked[step] = []
        return collect()
    }

    override fileprivate func arrange(_ width: CGFloat, apply: Bool) -> CGFloat {
        let side = Odin.pt(14)
        var y = Odin.pt(12)
        let line = header.text?.isEmpty == false ? ceil(header.font.lineHeight) : 0
        if apply {
            let reach = Odin.pt(26)
            close.frame = CGRect(x: width - reach - Odin.pt(8), y: Odin.pt(6), width: reach, height: reach)
            header.frame = CGRect(x: side, y: y, width: close.frame.minX - side, height: line)
        }
        if line > 0 { y += line + Odin.pt(5) }
        let room = width - side * 2 - (line > 0 || close.isHidden ? 0 : Odin.pt(22))
        let height = ceil(question.sizeThatFits(CGSize(width: room, height: .greatestFiniteMagnitude)).height)
        if apply { question.frame = CGRect(x: side, y: y, width: room, height: height) }
        y += height + Odin.pt(6)
        for row in options {
            let height = row.height(width - Odin.pt(12))
            if apply { row.frame = CGRect(x: Odin.pt(6), y: y, width: width - Odin.pt(12), height: height) }
            y += height
        }
        guard many || step > 0 else { return y + Odin.pt(6) }
        y += Odin.pt(6)
        let tall = Odin.pt(33), edge = Odin.pt(10)
        if apply {
            let size = Self.width(onward)
            onward.frame = CGRect(x: width - edge - size, y: y, width: size, height: tall)
            let backSize = Self.width(back)
            back.frame = CGRect(x: (onward.isHidden ? width - edge : onward.frame.minX - Odin.pt(6)) - backSize, y: y, width: backSize, height: tall)
        }
        return y + tall + edge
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
