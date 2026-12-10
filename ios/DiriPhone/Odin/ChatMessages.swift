import UIKit

/// One turn in the chat, laid out by hand so a long chat scrolls without
/// guessing heights.
@MainActor
class TurnView: UIView, Sized {
    /// The reader opened or closed something; the chat lays itself out again.
    var onResize: () -> Void = {}
    func height(_ width: CGFloat) -> CGFloat { 0 }
}

/// What the person wrote: a bubble on the right, at most 80% of the column.
final class UserTurn: TurnView {
    private let bubble = BorderedView(), text = ProseText(), note = UILabel(Odin.font(12), Odin.Ink.muted)
    private let action = OdinButton(), other = OdinButton()
    private var pictures: [UIImageView] = []
    private var value = ""
    var load: (String) async -> UIImage? = { _ in nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        bubble.backgroundColor = Odin.Ink.surface2
        bubble.layer.cornerRadius = Odin.pt(18)
        addSubview(bubble)
        bubble.addSubview(text)
        addSubview(note)
        note.numberOfLines = 0
        note.textAlignment = .right
        for button in [action, other] {
            button.titleLabel?.font = Odin.font(12)
            button.setTitleColor(Odin.Ink.text, for: .normal)
            button.reach = 7
            addSubview(button)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ string: String, pictures paths: [String] = [], note words: String? = nil, dim: Bool = false, action title: String? = nil,
             remove: (() -> Void)? = nil, _ run: (() -> Void)? = nil) {
        if string != value {
            value = string
            text.attributedText = Prose.inline(AttributedString(string), size: Odin.body, height: 22)
        }
        bubble.isHidden = string.isEmpty
        bubble.alpha = dim ? 0.6 : 1
        note.text = words
        note.isHidden = words == nil
        action.isHidden = title == nil
        action.setTitle(title, for: .normal)
        action.onTap = run
        other.isHidden = remove == nil
        other.setTitle("Remove", for: .normal)
        other.onTap = remove
        if pictures.count != paths.count {
            pictures.forEach { $0.removeFromSuperview() }
            pictures = paths.map { path in
                let view = UIImageView()
                view.backgroundColor = Odin.Ink.surface2
                view.contentMode = .scaleAspectFill
                view.clipsToBounds = true
                view.layer.cornerRadius = Odin.pt(14)
                view.layer.cornerCurve = .continuous
                addSubview(view)
                Task { view.image = await load(path) }
                return view
            }
        }
        setNeedsLayout()
    }

    /// The words under a message and its buttons share a line when they fit;
    /// a longer sentence gets lines of its own.
    private func footer(_ width: CGFloat) -> (note: CGSize, actions: CGFloat, stacked: Bool, height: CGFloat) {
        var actions: CGFloat = 0
        for button in [action, other] where !button.isHidden {
            button.sizeToFit()
            actions += button.bounds.width + (actions > 0 ? Odin.pt(14) : 0)
        }
        guard !note.isHidden else { return (.zero, actions, false, actions > 0 ? Odin.pt(22) : 0) }
        let one = note.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        let room = width * 0.8
        if ceil(one.width) + (actions > 0 ? actions + Odin.pt(10) : 0) <= room {
            return (CGSize(width: ceil(one.width), height: Odin.pt(17)), actions, false, Odin.pt(22))
        }
        let fitted = note.sizeThatFits(CGSize(width: room, height: .greatestFiniteMagnitude))
        let size = CGSize(width: min(room, ceil(fitted.width)), height: ceil(fitted.height))
        return (size, actions, actions > 0, Odin.pt(5) + size.height + (actions > 0 ? Odin.pt(22) : 0))
    }

    private var above: CGFloat { pictures.isEmpty ? 0 : Odin.pt(64) + (bubble.isHidden ? 0 : Odin.pt(8)) }

    private func fit(_ width: CGFloat) -> CGSize {
        guard !bubble.isHidden else { return .zero }
        let side = Odin.pt(14)
        let size = text.sizeThatFits(CGSize(width: width * 0.8 - side * 2, height: .greatestFiniteMagnitude))
        return CGSize(width: ceil(size.width) + side * 2, height: ceil(size.height) + Odin.pt(18))
    }

    override func height(_ width: CGFloat) -> CGFloat { above + fit(width).height + footer(width).height }

    override func layoutSubviews() {
        super.layoutSubviews()
        var right = bounds.width
        for view in pictures.reversed() {
            view.frame = CGRect(x: right - Odin.pt(64), y: 0, width: Odin.pt(64), height: Odin.pt(64))
            right = view.frame.minX - Odin.pt(8)
        }
        let size = fit(bounds.width)
        bubble.frame = CGRect(x: bounds.width - size.width, y: above, width: size.width, height: size.height)
        text.frame = bubble.bounds.insetBy(dx: Odin.pt(14), dy: Odin.pt(9))
        let footer = footer(bounds.width), line = Odin.pt(17)
        var y = bubble.frame.maxY + Odin.pt(5)
        if !note.isHidden {
            let end = bounds.width - Odin.pt(4) - (footer.stacked || footer.actions == 0 ? 0 : footer.actions + Odin.pt(10))
            note.frame = CGRect(x: end - footer.note.width, y: y, width: footer.note.width, height: footer.note.height)
            if footer.stacked { y = note.frame.maxY + Odin.pt(5) }
        }
        var x = bounds.width - Odin.pt(4)
        for button in [action, other] where !button.isHidden {
            button.frame = CGRect(x: x - button.bounds.width, y: y, width: button.bounds.width, height: line)
            x = button.frame.minX - Odin.pt(14)
        }
    }
}

/// The agent's side: its mark and what it is doing or did, the steps behind
/// that line, then the reply.
final class AgentTurn: TurnView {
    private let mark = UIImageView(), head = UILabel(), chevron = UIImageView(), headButton = OdinButton()
    private let steps = StepsView()
    private let problem = ProseText()
    private var answers: [ProseText] = []
    private var parts: [(part: ProsePart, view: Sized)] = []
    private var open = false
    private var touched = false
    private var message: ChatMessage?
    private var clock: Timer?
    private var activity: String?
    private var agent = ""
    private var started: Double?

    override init(frame: CGRect) {
        super.init(frame: frame)
        head.lineBreakMode = .byTruncatingTail
        chevron.contentMode = .center
        chevron.tintColor = Odin.Ink.muted
        chevron.image = OdinIcon.chevronRight.image(11)
        headButton.pressedFill = .clear
        headButton.reach = 8
        headButton.accessibilityIdentifier = "turn-steps"
        headButton.onTap = { [weak self] in self?.toggle() }
        steps.clipsToBounds = true
        for view in [mark, head, chevron, steps, problem, headButton] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ entry: ChatStore.Entry, session: SessionRecord?, live: Bool) {
        message = entry.message
        let running = live && entry.message.isStreaming
        activity = running ? session?.activity : nil
        started = entry.message.startedAt
        if let session {
            let image = session.mark(15)
            agent = session.effectiveKind.displayName.capitalized
            mark.image = image.image
            mark.tintColor = image.tint
        }
        if !touched { open = running && !(entry.message.steps ?? []).isEmpty }
        steps.set(entry.message.steps ?? [], live: running)
        describe()
        clock?.invalidate()
        if running {
            clock = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.describe() }
            }
        }

        let next = ProsePart.split(entry.blocks)
        for (index, part) in next.enumerated() {
            if index < parts.count, parts[index].part == part { continue }
            if index < parts.count, parts[index].part.kind == part.kind {
                parts[index].part = part
                fill(parts[index].view, part)
                continue
            }
            let view = make(part)
            fill(view, part)
            addSubview(view)
            if index < parts.count {
                parts[index].view.removeFromSuperview()
                parts[index] = (part, view)
            } else {
                parts.append((part, view))
            }
        }
        while parts.count > next.count { parts.removeLast().view.removeFromSuperview() }

        answers.forEach { $0.removeFromSuperview() }
        answers = (entry.message.asked ?? []).map { asked in
            let view = ProseText()
            let line = Prose.inline(AttributedString(asked.question), size: 13, color: Odin.Ink.muted)
            line.append(Prose.inline(AttributedString("  " + asked.answer), size: 13, color: asked.denied == true ? Odin.Ink.failed : Odin.Ink.text))
            view.attributedText = line
            addSubview(view)
            return view
        }
        problem.isHidden = entry.message.error == nil
        if let error = entry.message.error { problem.attributedText = Prose.inline(AttributedString(error), size: 13, color: Odin.Ink.failed) }
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { clock?.invalidate() }
    }

    private func describe() {
        guard let message else { return }
        let count = message.steps?.count ?? 0
        let words: String, meta: String?
        if activity != nil || (message.isStreaming && clockRuns) {
            words = activity ?? (message.text.isEmpty ? "Working" : "Writing")
            meta = started.map { SidebarOutline.worked(Date().timeIntervalSince1970 - $0 / 1000) }
        } else {
            words = message.workedSeconds.map { "Worked for \(SidebarOutline.worked($0))" } ?? (count > 0 ? "Worked" : message.model ?? agent)
            meta = count == 0 ? nil : count == 1 ? "1 step" : "\(count) steps"
        }
        let line = NSMutableAttributedString(string: words, attributes: [.font: Odin.font(13), .foregroundColor: Odin.Ink.secondary])
        if let meta {
            line.append(NSAttributedString(string: "  ·  " + meta, attributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 13 * Odin.scale, weight: .regular), .foregroundColor: Odin.Ink.muted.withAlphaComponent(0.85),
            ]))
        }
        head.attributedText = line
        chevron.isHidden = count == 0
        headButton.isEnabled = count > 0
        headButton.accessibilityLabel = line.string
        headButton.accessibilityValue = count > 0 ? (open ? "Open" : "Closed") : nil
        setNeedsLayout()
    }

    private var clockRuns: Bool { clock?.isValid ?? false }

    private func toggle() {
        Haptics.play(.pick)
        touched = true
        open.toggle()
        describe()
        onResize()
    }

    private func make(_ part: ProsePart) -> Sized {
        switch part {
        case .text: ProseText()
        case .quote: QuoteView()
        case .code: CodeView()
        case .table: TableView()
        case .rule: RuleView()
        }
    }

    private func fill(_ view: Sized, _ part: ProsePart) {
        switch part {
        case let .text(blocks): (view as? ProseText)?.attributedText = Prose.string(blocks)
        case let .quote(text): (view as? QuoteView)?.set(text)
        case let .code(language, code): (view as? CodeView)?.set(code, language: language)
        case let .table(header, rows): (view as? TableView)?.set(header: header, rows: rows)
        case .rule: break
        }
    }

    /// Places everything, or only measures when `apply` is false.
    private func arrange(_ width: CGFloat, apply: Bool) -> CGFloat {
        let bar = Odin.pt(22)
        var y = bar
        let indent = Odin.pt(22)
        if apply {
            mark.bounds.size = mark.image?.size ?? .zero
            mark.center = CGPoint(x: mark.bounds.width / 2, y: bar / 2)
            let room = width - indent - (chevron.isHidden ? 0 : Odin.pt(18))
            let size = head.sizeThatFits(CGSize(width: room, height: bar))
            head.frame = CGRect(x: indent, y: 0, width: min(size.width, room), height: bar)
            chevron.bounds.size = chevron.image?.size ?? .zero
            chevron.center = CGPoint(x: head.frame.maxX + Odin.pt(10), y: bar / 2)
            chevron.transform = CGAffineTransform(rotationAngle: open ? .pi / 2 : 0)
            headButton.frame = CGRect(x: 0, y: 0, width: chevron.isHidden ? head.frame.maxX : chevron.frame.maxX, height: bar)
        }
        let stepsHeight = steps.height(width)
        if open, stepsHeight > 0 { y += Odin.pt(6) + stepsHeight }
        if apply {
            steps.frame = CGRect(x: 0, y: bar + Odin.pt(6), width: width, height: open ? stepsHeight : 0)
            steps.alpha = open ? 1 : 0
        }
        for (index, item) in parts.enumerated() {
            y += Odin.pt(index == 0 ? 10 : 12)
            let height = item.view.height(width)
            if apply { item.view.frame = CGRect(x: 0, y: y, width: width, height: height) }
            y += height
        }
        for view in answers + (problem.isHidden ? [] : [problem]) {
            y += Odin.pt(10)
            let height = view.height(width)
            if apply { view.frame = CGRect(x: 0, y: y, width: width, height: height) }
            y += height
        }
        return y
    }

    override func height(_ width: CGFloat) -> CGFloat { arrange(width, apply: false) }

    override func layoutSubviews() {
        super.layoutSubviews()
        _ = arrange(bounds.width, apply: true)
    }
}

/// What the agent did, one line each, along a thin rail.
final class StepsView: UIView, Sized {
    private let rail = UIView(), scroll = UIScrollView()
    private var rows: [(mark: UIImageView, dot: UIView, label: UILabel)] = []
    private var items: [ChatMessage.Step] = []
    private var live = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        rail.backgroundColor = Odin.Ink.border
        scroll.showsVerticalScrollIndicator = false
        addSubview(scroll)
        scroll.addSubview(rail)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var rowHeight: CGFloat { Odin.pt(23) }
    private var limit: CGFloat { Odin.pt(312) }

    func set(_ steps: [ChatMessage.Step], live: Bool) {
        guard steps != items || live != self.live else { return }
        items = steps
        self.live = live
        while rows.count < steps.count {
            let row = (UIImageView(), UIView(), UILabel())
            row.1.layer.cornerRadius = Odin.pt(2.5)
            row.2.lineBreakMode = .byTruncatingMiddle
            [row.0, row.1, row.2].forEach { scroll.addSubview($0) }
            rows.append(row)
        }
        while rows.count > steps.count {
            let row = rows.removeLast()
            [row.mark, row.dot, row.label].forEach { $0.removeFromSuperview() }
        }
        for (index, step) in steps.enumerated() {
            let row = rows[index], now = live && index == steps.count - 1
            let icon: OdinIcon? = if step.failed == true { .alert } else {
                switch step.kind {
                case "edit": .edit
                case "command": .terminal
                case "read": .file
                case "search": .search
                default: nil
                }
            }
            row.mark.image = icon?.image(11.5)
            row.mark.tintColor = step.failed == true ? Odin.Ink.failed : Odin.Ink.muted
            row.mark.backgroundColor = Odin.Ink.surface1
            row.mark.isHidden = now || icon == nil
            row.dot.isHidden = !row.mark.isHidden
            row.dot.backgroundColor = now ? Odin.Ink.running : Odin.Ink.muted
            row.label.text = step.label
            row.label.font = Odin.font(12.5)
            row.label.textColor = now ? Odin.Ink.text : Odin.Ink.muted
        }
        setNeedsLayout()
    }

    func height(_ width: CGFloat) -> CGFloat { min(limit, CGFloat(items.count) * rowHeight) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let total = CGFloat(items.count) * rowHeight
        let followed = scroll.contentOffset.y >= scroll.contentSize.height - scroll.bounds.height - 4
        scroll.frame = CGRect(x: 0, y: 0, width: bounds.width, height: min(limit, total))
        scroll.contentSize = CGSize(width: bounds.width, height: total)
        scroll.isScrollEnabled = total > limit
        let x = Odin.pt(7.5)
        rail.frame = CGRect(x: x - 0.5, y: rowHeight / 2, width: 1, height: max(0, total - rowHeight))
        for (index, row) in rows.enumerated() {
            let middle = (CGFloat(index) + 0.5) * rowHeight
            let size = row.mark.image?.size ?? .zero
            row.mark.frame = CGRect(x: x - size.width / 2, y: middle - size.height / 2, width: size.width, height: size.height)
            let dot = Odin.pt(5)
            row.dot.frame = CGRect(x: x - dot / 2, y: middle - dot / 2, width: dot, height: dot)
            row.label.frame = CGRect(x: Odin.pt(22), y: middle - rowHeight / 2, width: bounds.width - Odin.pt(22), height: rowHeight)
        }
        if total > limit, followed { scroll.contentOffset.y = total - limit }
    }
}
