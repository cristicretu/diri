import UIKit

/// One turn in the chat, laid out by hand. The chat measures turns without
/// views and keeps views only for the turns near the screen.
@MainActor
class TurnView: UIView, UIContextMenuInteractionDelegate {
    /// What holding the turn offers.
    var contextMenu: (() -> UIMenu?)? {
        didSet { if (oldValue == nil) != (contextMenu == nil) { TurnView.yieldHolding(in: self) } }
    }

    private static func yieldHolding(in view: UIView) {
        if let text = view as? ProseText { text.yieldHolding() } else { view.subviews.forEach(yieldHolding) }
    }

    /// Scrolled away, until another turn is shown in it. It stays where it is,
    /// hidden: taking it out and putting it back goes through all its views.
    func rest() {
        endEditing(true) // words selected in it
        isHidden = true
    }

    /// The turn is done with: its parts go to those that need some next.
    func giveParts() {}

    /// Whether holding the turn's words is for its menu.
    var holds: Bool { contextMenu != nil }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        // The view that is held may be a part of the turn, as a bubble is.
        guard !isSelected(at: convert(location, from: interaction.view)), let menu = contextMenu?() else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }

    /// The app holds the keyboard's shortcuts, and iOS brings the keyboard up
    /// for that when a menu opens, over the menu. It lets go until it closes.
    private weak var shortcuts: UIResponder?

    final func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        var holder: UIResponder? = next
        while let current = holder, !current.isFirstResponder { holder = current.next }
        shortcuts = holder
        holder?.resignFirstResponder()
    }

    final func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        guard let shortcuts else { return }
        self.shortcuts = nil
        let back = { [weak self] in
            // Quote starts typing, which keeps the keyboard.
            guard let window = self?.window, !TurnView.isTyping(in: window) else { return }
            shortcuts.becomeFirstResponder()
        }
        if let animator { animator.addCompletion(back) } else { back() }
    }

    private static func isTyping(in view: UIView) -> Bool { view.isFirstResponder || view.subviews.contains(where: isTyping) }

    /// Selected words keep their handles: resting on one is no hold.
    final func isSelected(at point: CGPoint) -> Bool {
        var view = hitTest(point, with: nil)
        while let current = view, current !== self {
            if let text = current as? ProseText { return text.isSelected(at: convert(point, to: text)) }
            view = current.superview
        }
        return false
    }
}

/// What the person wrote: a bubble on the right, at most 80% of the column.
final class UserTurn: TurnView {
    /// Everything that decides how the turn looks and how tall it is.
    struct Content: Equatable {
        var text: String
        var pictures: [String] = []
        var attachments: [ChatMessage.Attachment] = []
        var note: String?
        var dim = false
        var dashed = false
        var action: String?
        var removable = false
        /// Long quotes show whole.
        var opened = false

        var imageAttachments: [ChatMessage.Attachment] {
            if !attachments.isEmpty { return attachments.filter { $0.url != nil && $0.isImage } }
            return pictures.map { ChatMessage.Attachment(name: ($0 as NSString).lastPathComponent, url: $0, kind: "image") }
        }

        var fileAttachments: [ChatMessage.Attachment] {
            attachments.filter { $0.url != nil && !$0.isImage }
        }
    }

    /// What a bubble holds, top to bottom.
    private enum Piece {
        case words(NSAttributedString)
        case quote(QuoteBlock.Look)
    }

    /// A message's words, set in type once and measured once per width, shared
    /// by the chat's measuring and the bubble, as `SetPart` is for a reply.
    @MainActor
    private final class Words {
        let pieces: [Piece]
        private var fitted: (width: CGFloat, size: CGSize, frames: [CGRect])?

        private struct Key: Hashable { let text: String, opened: Bool }
        private static var cache: [Key: Words] = [:]
        private static var scale: CGFloat = 0

        private init(_ pieces: [Piece]) { self.pieces = pieces }

        static func of(_ content: Content) -> Words {
            // A new text size sets everything again.
            if scale != Odin.scale || cache.count > 1000 {
                cache.removeAll()
                scale = Odin.scale
            }
            let key = Key(text: content.text, opened: content.opened)
            if let known = cache[key] { return known }
            let words = Words(UserTurn.pieces(content))
            cache[key] = words
            return words
        }

        func fit(_ width: CGFloat) -> (size: CGSize, frames: [CGRect]) {
            if let fitted, fitted.width == width { return (fitted.size, fitted.frames) }
            let (size, frames) = UserTurn.fit(pieces, width)
            fitted = (width, size, frames)
            return (size, frames)
        }
    }

    private let bubble = BorderedView(), dashLayer = CAShapeLayer(), note = UILabel(Odin.font(12), Odin.Ink.muted)
    private let action = OdinButton(), other = OdinButton()
    /// Holds the pictures, so VoiceOver reads them as one when no words do.
    private let strip = UIView()
    private var pictureButtons: [UIButton] = []
    private var fileButtons: [OdinButton] = []
    private var content = Content(text: "")
    private var shownImages: [ChatMessage.Attachment] = []
    private var shownFiles: [ChatMessage.Attachment] = []
    private var words: Words?
    private var texts: [ProseText] = [], quotes: [QuoteBlock] = []
    private var scale: CGFloat = 0
    var load: (String) async -> UIImage? = { _ in nil }
    var onTapAttachment: ((ChatMessage.Attachment) -> Void)?
    var onTapBubble: (() -> Void)?
    /// The reader opened or closed the message's long quotes.
    var onToggleQuotes: (() -> Void)?
    var onOpenLink: ((URL) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        bubble.backgroundColor = Odin.Ink.surface2
        bubble.layer.cornerRadius = Odin.pt(18)
        dashLayer.fillColor = UIColor.clear.cgColor
        dashLayer.lineWidth = 1.25
        dashLayer.lineDashPattern = [5, 4]
        dashLayer.isHidden = true
        bubble.layer.addSublayer(dashLayer)
        bubble.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(bubbleTapped(_:))))
        bubble.addInteraction(UIContextMenuInteraction(delegate: self))
        addSubview(strip)
        strip.accessibilityTraits = .image
        strip.accessibilityIdentifier = "message-pictures"
        addSubview(bubble)
        addSubview(note)
        note.numberOfLines = 0
        note.textAlignment = .right
        for button in [action, other] {
            UserTurn.style(button)
            addSubview(button)
        }
        action.accessibilityIdentifier = "turn-action-primary"
        other.accessibilityIdentifier = "turn-action-remove"
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func bubbleTapped(_ tap: UITapGestureRecognizer) {
        let block = quotes.first { !$0.isHidden && $0.frame.contains(tap.location(in: bubble)) }
        if let block, content.opened || QuoteBlock.isCut(block.look, width: block.bounds.width) { onToggleQuotes?() } else { onTapBubble?() }
    }

    private static func style(_ button: OdinButton) {
        button.titleLabel?.font = Odin.font(12, .medium)
        button.setTitleColor(Odin.Ink.text, for: .normal)
        button.reach = 7
    }

    static func string(_ text: String) -> NSAttributedString {
        var attributed = AttributedString(text)
        FileLinkParser.linkifyFileReferences(in: &attributed)
        return Prose.inline(attributed, size: Odin.body, height: 22)
    }

    private static func pieces(_ content: Content) -> [Piece] {
        guard !content.text.isEmpty else { return [] }
        return Quotes.parts(content.text).map { part in
            switch part {
            case let .text(words): .words(string(words))
            case let .quote(words, number): .quote(.init(text: Quotes.preview(words), number: number, lines: content.opened ? 0 : 6))
            }
        }
    }

    override func giveParts() {
        for text in texts {
            text.removeFromSuperview()
            SpareParts.keep(text)
        }
        texts = []
        words = nil
    }

    /// A view for each piece. Those a message needs no more wait, hidden, for the next one.
    private func fill() {
        var texts = 0, quotes = 0
        for piece in words?.pieces ?? [] {
            switch piece {
            case let .words(string):
                if texts == self.texts.count {
                    let view = SpareParts.take { ProseText() }
                    view.onOpenLink = { [weak self] url in self?.onOpenLink?(url) }
                    self.texts.append(view)
                    bubble.addSubview(view)
                }
                self.texts[texts].attributedText = string
                texts += 1
            case let .quote(look):
                if quotes == self.quotes.count {
                    let view = QuoteBlock()
                    self.quotes.append(view)
                    bubble.addSubview(view)
                }
                self.quotes[quotes].set(look)
                quotes += 1
            }
        }
        for (index, view) in self.texts.enumerated() { view.isHidden = index >= texts }
        for (index, view) in self.quotes.enumerated() { view.isHidden = index >= quotes }
    }

    func set(_ content: Content, remove: (() -> Void)? = nil, _ run: (() -> Void)? = nil) {
        if content.text != self.content.text || content.opened != self.content.opened || words == nil || scale != Odin.scale {
            scale = Odin.scale
            words = Words.of(content)
            fill()
        }
        self.content = content
        bubble.isHidden = content.text.isEmpty
        bubble.backgroundColor = content.dashed ? Odin.Ink.surface1 : Odin.Ink.surface2
        bubble.alpha = content.dim ? 0.72 : 1
        dashLayer.isHidden = !content.dashed
        bubble.layer.borderWidth = content.dashed ? 0 : 1 / max(traitCollection.displayScale, 1)
        note.text = content.note
        note.isHidden = content.note == nil
        action.isHidden = content.action == nil
        action.setTitle(content.action, for: .normal)
        action.onTap = run
        other.isHidden = !content.removable
        other.setTitle("Remove", for: .normal)
        other.setTitleColor(Odin.Ink.muted, for: .normal)
        other.onTap = remove

        let imgs = content.imageAttachments
        if shownImages != imgs {
            shownImages = imgs
            pictureButtons.forEach { $0.removeFromSuperview() }
            pictureButtons = imgs.map { att in
                let btn = UIButton(type: .custom)
                btn.backgroundColor = Odin.Ink.surface2
                btn.imageView?.contentMode = .scaleAspectFill
                btn.contentHorizontalAlignment = .fill
                btn.contentVerticalAlignment = .fill
                btn.clipsToBounds = true
                btn.layer.cornerRadius = Odin.pt(14)
                btn.layer.cornerCurve = .continuous
                btn.accessibilityLabel = att.name
                btn.accessibilityIdentifier = "user-attachment-image"
                btn.addAction(UIAction { [weak self] _ in
                    Haptics.play(.light)
                    self?.onTapAttachment?(att)
                }, for: .touchUpInside)
                strip.addSubview(btn)
                if let url = att.url {
                    Task { [load] in
                        let image = await load(url)
                        if btn.superview != nil { btn.setImage(image, for: .normal) }
                    }
                }
                return btn
            }
        }

        let files = content.fileAttachments
        if shownFiles != files {
            shownFiles = files
            fileButtons.forEach { $0.removeFromSuperview() }
            fileButtons = files.map { att in
                let chip = OdinButton()
                chip.setTitle(att.name, for: .normal)
                chip.titleLabel?.font = Odin.font(12, .medium)
                chip.titleLabel?.lineBreakMode = .byTruncatingMiddle
                chip.setTitleColor(Odin.Ink.text, for: .normal)
                chip.setImage(Self.fileIcon(for: att).image(13), for: .normal)
                chip.tintColor = Odin.Ink.secondary
                chip.fill = Odin.Ink.surface2
                chip.contentEdgeInsets = UIEdgeInsets(top: 0, left: Odin.pt(10), bottom: 0, right: Odin.pt(12))
                chip.imageEdgeInsets = UIEdgeInsets(top: 0, left: -Odin.pt(4), bottom: 0, right: Odin.pt(4))
                chip.accessibilityLabel = "Open \(att.name)"
                chip.accessibilityIdentifier = "user-attachment-file"
                chip.onTap = { [weak self] in
                    Haptics.play(.light)
                    self?.onTapAttachment?(att)
                }
                addSubview(chip)
                return chip
            }
        }
        strip.isAccessibilityElement = content.text.isEmpty && !imgs.isEmpty
        strip.accessibilityLabel = imgs.count == 1 ? "Picture" : "\(imgs.count) pictures"
        setNeedsLayout()
    }

    private static func fileIcon(for att: ChatMessage.Attachment) -> OdinIcon {
        switch FilePreviewKind.classify(path: att.name, mime: att.mime, hintKind: att.kind) {
        case .html: .globe
        default: .file
        }
    }

    private static let measuringNote = UILabel(Odin.font(12), Odin.Ink.muted)
    private static let measuringButton = OdinButton()

    /// The words under a message and its buttons share a line when they fit;
    /// a longer sentence gets lines of its own.
    private static func footer(_ content: Content, _ width: CGFloat) -> (note: CGSize, buttons: [CGFloat], stacked: Bool, height: CGFloat) {
        var buttons: [CGFloat] = []
        for title in [content.removable ? "Remove" : nil, content.action].compactMap(\.self) {
            let button = measuringButton
            style(button)
            button.setTitle(title, for: .normal)
            button.sizeToFit()
            buttons.append(button.bounds.width)
        }
        let actions = buttons.reduce(0, +) + Odin.pt(14) * CGFloat(max(0, buttons.count - 1))
        guard let words = content.note else { return (.zero, buttons, false, actions > 0 ? Odin.pt(22) : 0) }
        let label = measuringNote
        label.font = Odin.font(12)
        label.numberOfLines = 0
        label.text = words
        let one = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        let room = width * 0.92
        if ceil(one.width) + (actions > 0 ? actions + Odin.pt(10) : 0) <= room {
            return (CGSize(width: ceil(one.width), height: Odin.pt(17)), buttons, false, Odin.pt(22))
        }
        let fitted = label.sizeThatFits(CGSize(width: room, height: .greatestFiniteMagnitude))
        let size = CGSize(width: min(room, ceil(fitted.width)), height: ceil(fitted.height))
        return (size, buttons, actions > 0, Odin.pt(5) + size.height + (actions > 0 ? Odin.pt(22) : 0))
    }

    private static func above(_ content: Content) -> CGFloat {
        var h: CGFloat = 0
        if !content.imageAttachments.isEmpty {
            h += Odin.pt(64) + (content.text.isEmpty && content.fileAttachments.isEmpty ? 0 : Odin.pt(8))
        }
        if !content.fileAttachments.isEmpty {
            h += CGFloat(content.fileAttachments.count) * Odin.pt(32) + CGFloat(max(0, content.fileAttachments.count - 1)) * Odin.pt(6)
            if !content.text.isEmpty { h += Odin.pt(8) }
        }
        return h
    }

    /// The bubble's size, and where each piece goes in it.
    private static func fit(_ pieces: [Piece], _ width: CGFloat) -> (size: CGSize, frames: [CGRect]) {
        guard !pieces.isEmpty else { return (.zero, []) }
        let side = Odin.pt(14), top = Odin.pt(9), room = width * 0.8 - side * 2
        var y = top, wide: CGFloat = 0, frames: [CGRect] = []
        for piece in pieces {
            let size = switch piece {
            case let .words(string): Measure.size(string, width: room)
            case let .quote(look): QuoteBlock.size(look, width: room)
            }
            if !frames.isEmpty { y += Odin.pt(8) }
            frames.append(CGRect(origin: CGPoint(x: side, y: y), size: size))
            y += size.height
            wide = max(wide, size.width)
        }
        for index in frames.indices { frames[index].size.width = wide }
        return (CGSize(width: wide + side * 2, height: y + top), frames)
    }

    static func height(_ content: Content, _ width: CGFloat) -> CGFloat {
        above(content) + Words.of(content).fit(width).size.height + footer(content, width).height
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        var topY: CGFloat = 0
        let side = Odin.pt(64), gap = Odin.pt(8)
        let wide = max(0, (side + gap) * CGFloat(pictureButtons.count) - gap)
        strip.frame = CGRect(x: bounds.width - wide, y: topY, width: wide, height: pictureButtons.isEmpty ? 0 : side)
        for (index, view) in pictureButtons.enumerated() {
            view.frame = CGRect(x: (side + gap) * CGFloat(index), y: 0, width: side, height: side)
        }
        if !pictureButtons.isEmpty { topY += side + Odin.pt(8) }

        let chipH = Odin.pt(32)
        for (idx, chip) in fileButtons.enumerated() {
            chip.sizeToFit()
            let w = min(bounds.width * 0.8, ceil(chip.bounds.width) + Odin.pt(6))
            chip.frame = CGRect(x: bounds.width - w, y: topY, width: w, height: chipH)
            chip.layer.cornerRadius = chipH / 2
            topY += chipH + (idx + 1 < fileButtons.count ? Odin.pt(6) : Odin.pt(8))
        }

        let (size, frames) = words?.fit(bounds.width) ?? (.zero, [])
        bubble.frame = CGRect(x: bounds.width - size.width, y: UserTurn.above(content), width: size.width, height: size.height)
        if !dashLayer.isHidden {
            dashLayer.strokeColor = Odin.Ink.borderStrong.resolvedColor(with: traitCollection).cgColor
            dashLayer.path = UIBezierPath(roundedRect: bubble.bounds.insetBy(dx: 0.75, dy: 0.75), cornerRadius: bubble.layer.cornerRadius).cgPath
        }
        var texts = texts.makeIterator(), quotes = quotes.makeIterator()
        for (piece, frame) in zip(words?.pieces ?? [], frames) {
            switch piece {
            case .words: texts.next()?.frame = frame
            case .quote: quotes.next()?.frame = frame
            }
        }
        let footer = UserTurn.footer(content, bounds.width), line = Odin.pt(17)
        let actions = footer.buttons.reduce(0, +) + Odin.pt(14) * CGFloat(max(0, footer.buttons.count - 1))
        let anchorBottom = content.text.isEmpty ? max(strip.frame.maxY, fileButtons.last?.frame.maxY ?? 0) : bubble.frame.maxY
        var y = anchorBottom + Odin.pt(5)
        if !note.isHidden {
            let end = bounds.width - Odin.pt(4) - (footer.stacked || actions == 0 ? 0 : actions + Odin.pt(10))
            note.frame = CGRect(x: end - footer.note.width, y: y, width: footer.note.width, height: footer.note.height)
            if footer.stacked { y = note.frame.maxY + Odin.pt(5) }
        }
        var x = bounds.width - Odin.pt(4)
        for (button, width) in zip([other, action].filter { !$0.isHidden }, footer.buttons) {
            button.frame = CGRect(x: x - width, y: y, width: width, height: line)
            x = button.frame.minX - Odin.pt(14)
        }
    }
}

/// The agent's side: its mark and what it is doing or did, the steps behind
/// that line, then the reply.
final class AgentTurn: TurnView {
    /// A reply set in type, which is all its height depends on besides
    /// whether its steps are open.
    struct Shape {
        var parts: [SetPart]
        /// What names each code block for `CodeWrap`; nil for other parts.
        var keys: [String?]
        /// Answers given along the way, then any error.
        var notes: [NSAttributedString]
        var steps: Int

        /// `before`: the same reply a few words ago, whose parts are mostly still right.
        @MainActor init(_ message: ChatMessage, blocks: [MarkdownBlock], after before: Shape? = nil) {
            let split = ProsePart.split(blocks)
            parts = if let before {
                split.enumerated().map { SetPart.of($1, was: $0 < before.parts.count ? before.parts[$0] : nil, arriving: message.isStreaming) }
            } else { split.map(SetPart.of) }
            var code = 0
            keys = parts.map { set in
                guard case .code = set.part else { return nil }
                defer { code += 1 }
                return "\(message.id) \(message.startedAt ?? 0) \(code)"
            }
            notes = (message.asked ?? []).map { asked in
                let line = Prose.inline(AttributedString(asked.question), size: 13, color: Odin.Ink.muted)
                line.append(Prose.inline(AttributedString("  " + asked.answer), size: 13, color: asked.denied == true ? Odin.Ink.failed : Odin.Ink.text))
                return line
            }
            if let error = message.error { notes.append(Prose.inline(AttributedString(error), size: 13, color: Odin.Ink.failed)) }
            steps = message.steps?.count ?? 0
        }

        @MainActor func height(_ index: Int, _ width: CGFloat) -> CGFloat {
            parts[index].height(width, wrapped: CodeWrap.isOn(keys[index]))
        }
    }

    /// The reader opened or closed the steps.
    var onToggle: (Bool) -> Void = { _ in }

    /// The reader wrapped or unwrapped a code block.
    var onWrap: () -> Void = {}

    var onSelectStep: (ChatMessage.Step) -> Void = { _ in }
    var onOpenLink: ((URL) -> Void)?
    var onOpenMedia: ((String, Bool) -> Void)?
    /// Takes the words selected in this reply into the message being written.
    var onQuote: ((String) -> Void)?
    /// What holding one paragraph, list item, code block or table offers: its
    /// Markdown, and what a copy of it is.
    var passageMenu: ((_ source: String, _ copy: String) -> UIMenu?)?
    var mediaContext: (sessionID: String, client: DiriClient?) = ("", nil)

    private let mark = UIImageView(), head = UILabel(), time = UILabel(), chevron = UIImageView(), headButton = OdinButton()
    /// What the open menu is about.
    private(set) var held = CGRect.zero
    private let steps = StepsView()
    private var notes: [ProseText] = []
    private var shownNotes: [NSAttributedString] = []
    private var shape: Shape?
    private var parts: [(set: SetPart, view: UIView)] = []
    private var open = false
    private var message: ChatMessage?
    private var clock: Timer?
    private var activity: String?
    /// It asked something and stands still until it is answered.
    private var waits = false
    private var agent = ""
    private var model: String?
    private var started: Double?

    override init(frame: CGRect) {
        super.init(frame: frame)
        head.lineBreakMode = .byTruncatingTail
        head.font = Odin.font(13)
        head.textColor = Odin.Ink.secondary
        time.font = .monospacedDigitSystemFont(ofSize: 13 * Odin.scale, weight: .regular)
        time.textColor = Odin.Ink.muted
        chevron.contentMode = .center
        chevron.tintColor = Odin.Ink.muted
        chevron.image = OdinIcon.chevronRight.image(11)
        headButton.pressedFill = .clear
        headButton.reach = 8
        headButton.accessibilityIdentifier = "turn-steps"
        headButton.onTap = { [weak self] in self?.toggle() }
        steps.clipsToBounds = true
        steps.onSelect = { [weak self] step in self?.onSelectStep(step) }
        for view in [mark, head, time, chevron, steps, headButton] as [UIView] { addSubview(view) }
        // Holding is for this; a double tap selects words.
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        if open, steps.frame.contains(location) { return nil }
        guard !isSelected(at: location), let passage = passage(at: location), let menu = passageMenu?(passage.source, passage.copy) else {
            held = bounds
            return super.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
        }
        held = passage.frame
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }

    /// The part of the reply at a point; nil between parts, and for a reply
    /// that is all one.
    func passage(at point: CGPoint) -> (source: String, copy: String, frame: CGRect)? {
        guard let message, let index = parts.firstIndex(where: { $0.view.frame.contains(point) }) else { return nil }
        // Each view's first block, counted as `ProsePart.split` joined them.
        var firsts: [Int] = [], count = 0
        for item in parts {
            firsts.append(count)
            if case let .text(blocks) = item.set.part { count += blocks.count } else { count += 1 }
        }
        var block = firsts[index], frame = parts[index].view.frame, copy: String?
        switch parts[index].set.part {
        case .text:
            guard let text = parts[index].view as? ProseText, let found = text.block(at: convert(point, to: text)) else { return nil }
            block += found.index
            frame = CGRect(x: 0, y: frame.minY + found.lines.minY, width: bounds.width, height: found.lines.height)
        case let .code(_, code): copy = code
        case .rule: return nil
        case .quote, .table, .media: break
        }
        let passages = MarkdownBlock.passages(message.text)
        guard passages.count > 1, let passage = passages.first(where: { $0.blocks.contains(block) }) else { return nil }
        // A blockquote has a view a line.
        for (first, item) in zip(firsts, parts) where passage.blocks.count > 1 && passage.blocks.contains(first) { frame = frame.union(item.view.frame) }
        return (passage.source, copy ?? passage.source, frame)
    }

    /// Something long lifts only around the finger, so the menu has room.
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration, highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        let finger = interaction.location(in: self).y, tall = min(held.height, Odin.pt(240)), top = min(max(held.minY, finger - tall / 2), held.maxY - tall)
        let look = UIPreviewParameters()
        look.backgroundColor = Odin.Ink.surface1
        look.visiblePath = UIBezierPath(roundedRect: CGRect(x: held.minX, y: top, width: held.width, height: tall).insetBy(dx: -Odin.pt(8), dy: -Odin.pt(held == bounds ? 8 : 4)), cornerRadius: Odin.pt(held == bounds ? 14 : 10))
        return UITargetedPreview(view: self, parameters: look)
    }

    /// Whether a turn's steps show before anyone touched them: while it runs.
    static func opensByItself(_ message: ChatMessage, live: Bool) -> Bool {
        live && message.isStreaming && !(message.steps ?? []).isEmpty
    }

    /// Whether a reply stands still until someone answers its agent, which then
    /// no longer counts as working.
    static func waits(_ message: ChatMessage, _ session: SessionRecord?) -> Bool {
        message.isStreaming && session?.attention == .needsInput
    }

    func set(_ entry: ChatStore.Entry, shape: Shape, session: SessionRecord?, live: Bool, open: Bool) {
        // Steps just closed may still be folding away, so they keep their lines.
        let folding = message?.id == entry.id && steps.hasLines
        message = entry.message
        let running = live && entry.message.isStreaming
        activity = running ? session?.activity : nil
        waits = Self.waits(entry.message, session)
        started = entry.message.startedAt
        if let session {
            let image = session.mark(15)
            agent = session.effectiveKind.displayName.capitalized
            model = entry.message.model.map { ModelTitle($0, id: "", provider: session.effectiveKind.id).text }
            mark.image = image.image
            mark.tintColor = waits ? Odin.Ink.asks : image.tint
        }
        self.open = open
        steps.set(entry.message.steps ?? [], live: running, shown: open || folding)
        describe()
        clock?.invalidate()
        clock = nil
        if running || waits {
            clock = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.describe() }
            }
        }

        for (index, set) in shape.parts.enumerated() {
            if index < parts.count, parts[index].set === set {
                (parts[index].view as? CodeView)?.key = shape.keys[index]
                continue
            }
            if index < parts.count, parts[index].set.part.kind == set.part.kind {
                parts[index].set = set
                fill(parts[index].view, set, key: shape.keys[index])
                continue
            }
            let view = reuse(set.part)
            fill(view, set, key: shape.keys[index])
            addSubview(view)
            if index < parts.count {
                retire(parts[index].view)
                parts[index] = (set, view)
            } else {
                parts.append((set, view))
            }
        }
        while parts.count > shape.parts.count { retire(parts.removeLast().view) }

        if shownNotes != shape.notes {
            shownNotes = shape.notes
            notes.forEach { $0.removeFromSuperview() }
            notes = shape.notes.map { line in
                let view = ProseText()
                view.attributedText = line
                addSubview(view)
                return view
            }
        }
        self.shape = shape
        setNeedsLayout()
    }

    /// For an answer that isn't the session's agent's: whose it is, and that it is still coming.
    func sign(_ provider: String, thinking: Bool) {
        let logo = OdinLogo(kind: provider)
        mark.image = logo?.image(15)
        mark.tintColor = logo?.tint
        agent = AgentKind(id: provider).displayName.capitalized
        activity = thinking ? "Thinking" : nil
        describe()
    }

    override func giveParts() {
        while let last = parts.popLast() { retire(last.view) }
    }

    override func rest() {
        super.rest()
        clock?.invalidate()
        clock = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            clock?.invalidate()
            clock = nil
        }
    }

    private func describe() {
        guard let message else { return }
        let count = message.steps?.count ?? 0
        let words: String, passed: String?
        if waits || activity != nil || (message.isStreaming && clockRuns) {
            words = waits ? "Waiting for you" : activity ?? (message.text.isEmpty ? "Working" : "Writing")
            passed = started.map { SidebarOutline.worked(Date().timeIntervalSince1970 - $0 / 1000) }
        } else {
            words = message.workedSeconds.map { "Worked for \(SidebarOutline.worked($0))" } ?? (count > 0 ? "Worked" : model ?? agent)
            passed = nil
        }
        if head.text != words { head.text = words }
        if time.text != passed { time.text = passed }
        chevron.isHidden = count == 0
        headButton.accessibilityTraits = count > 0 ? .button : .staticText
        headButton.accessibilityLabel = [words, passed, count == 0 ? nil : count == 1 ? "1 step" : "\(count) steps"].compactMap(\.self).joined(separator: ", ")
        headButton.accessibilityValue = count > 0 ? (open ? "Open" : "Closed") : nil
        setNeedsLayout()
    }

    private var clockRuns: Bool { clock?.isValid ?? false }

    private func toggle() {
        guard message?.steps?.isEmpty == false else { return }
        Haptics.play(.pick)
        open.toggle()
        // In place before the turn unfolds over them.
        if open { UIView.performWithoutAnimation { steps.show() } }
        describe()
        onToggle(open)
    }

    private func retire(_ view: UIView) {
        view.removeFromSuperview()
        SpareParts.keep(view)
    }

    private func reuse(_ part: ProsePart) -> UIView {
        switch part {
        case .text: SpareParts.take { ProseText() }
        case .quote: SpareParts.take { QuoteView() }
        case .code: SpareParts.take { CodeView() }
        case .table: SpareParts.take { TableView() }
        case .media: MediaBlockView()
        case .rule: SpareParts.take { RuleView() }
        }
    }

    private func fill(_ view: UIView, _ set: SetPart, key: String?) {
        switch set.part {
        case .text:
            guard let tv = view as? ProseText else { return }
            tv.attributedText = set.text
            tv.onOpenLink = { [weak self] url in self?.onOpenLink?(url) }
        case .quote:
            guard let qv = view as? QuoteView else { return }
            qv.set(set)
            qv.onOpenLink = { [weak self] url in self?.onOpenLink?(url) }
        case .code:
            guard let view = view as? CodeView else { return }
            view.set(set)
            view.key = key
            view.onWrap = { [weak self] in self?.onWrap() }
        case .table:
            guard let tv = view as? TableView else { return }
            tv.set(set)
            tv.onOpenLink = { [weak self] url in self?.onOpenLink?(url) }
        case let .media(alt, url, isVideo):
            guard let mv = view as? MediaBlockView else { return }
            mv.configure(alt: alt, url: url, isVideo: isVideo, sessionID: mediaContext.sessionID, client: mediaContext.client)
            mv.onOpen = { [weak self] mediaURL, vid in self?.onOpenMedia?(mediaURL, vid) }
        case .rule: break
        }
    }

    private static let bar: CGFloat = 22

    static func height(_ shape: Shape, open: Bool, _ width: CGFloat) -> CGFloat {
        var y = Odin.pt(bar)
        let steps = StepsView.height(count: shape.steps)
        if open, steps > 0 { y += Odin.pt(6) + steps }
        for index in shape.parts.indices { y += Odin.pt(index == 0 ? 10 : 12) + shape.height(index, width) }
        for note in shape.notes { y += Odin.pt(10) + Measure.size(note, width: width).height }
        return y
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width, bar = Odin.pt(AgentTurn.bar), indent = Odin.pt(22)
        mark.bounds.size = mark.image?.size ?? .zero
        mark.center = CGPoint(x: mark.bounds.width / 2, y: bar / 2)
        // The time stands at the line's end, so it does not push the words as it counts.
        let clock = time.text == nil ? 0 : ceil(time.intrinsicContentSize.width)
        time.frame = CGRect(x: width - clock, y: 0, width: clock, height: bar)
        let room = width - indent - (chevron.isHidden ? 0 : Odin.pt(18)) - (clock > 0 ? clock + Odin.pt(10) : 0)
        let size = head.sizeThatFits(CGSize(width: room, height: bar))
        head.frame = CGRect(x: indent, y: 0, width: min(size.width, room), height: bar)
        chevron.bounds.size = chevron.image?.size ?? .zero
        chevron.center = CGPoint(x: head.frame.maxX + Odin.pt(10), y: bar / 2)
        chevron.transform = CGAffineTransform(rotationAngle: open ? .pi / 2 : 0)
        headButton.frame = CGRect(x: 0, y: 0, width: chevron.isHidden ? head.frame.maxX : chevron.frame.maxX, height: bar)
        var y = bar
        let stepsHeight = StepsView.height(count: shape?.steps ?? 0)
        if open, stepsHeight > 0 { y += Odin.pt(6) + stepsHeight }
        steps.frame = CGRect(x: 0, y: bar + Odin.pt(6), width: width, height: open ? stepsHeight : 0)
        steps.alpha = open ? 1 : 0
        for (index, item) in parts.enumerated() {
            y += Odin.pt(index == 0 ? 10 : 12)
            let height = shape?.height(index, width) ?? item.set.height(width)
            item.view.frame = CGRect(x: 0, y: y, width: width, height: height)
            y += height
        }
        for (view, line) in zip(notes, shape?.notes ?? []) {
            y += Odin.pt(10)
            let height = Measure.size(line, width: width).height
            view.frame = CGRect(x: 0, y: y, width: width, height: height)
            y += height
        }
    }
}

/// What the agent did, one line each, along a thin rail.
final class StepsView: UIView {
    var onSelect: (ChatMessage.Step) -> Void = { _ in }

    private struct RowViews {
        let button: OdinButton
        let mark: UIImageView
        let dot: UIView
        let label: UILabel
        let diff: UILabel
        let chevron: UIImageView
    }

    private let rail = UIView(), scroll = UIScrollView()
    private var rows: [RowViews] = []
    private var items: [ChatMessage.Step] = []
    private var live = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        rail.backgroundColor = Odin.Ink.border
        scroll.showsVerticalScrollIndicator = false
        scroll.withoutEdgeEffects()
        addSubview(scroll)
        scroll.addSubview(rail)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private static var rowHeight: CGFloat { Odin.pt(24) }
    private static var limit: CGFloat { Odin.pt(312) }
    private var rowHeight: CGFloat { StepsView.rowHeight }
    private var limit: CGFloat { StepsView.limit }

    var hasLines: Bool { !rows.isEmpty }

    /// Lines are made only for steps that are open: most turns are read with
    /// theirs closed, and six views a step is most of what a turn is made of.
    func set(_ steps: [ChatMessage.Step], live: Bool, shown: Bool) {
        guard steps != items || live != self.live || (shown ? rows.count != steps.count : hasLines) else { return }
        items = steps
        self.live = live
        fill(shown ? steps : [])
        setNeedsLayout()
    }

    /// The reader opens the steps.
    func show() {
        guard rows.count != items.count else { return }
        fill(items)
        setNeedsLayout()
        layoutIfNeeded()
    }

    private func fill(_ steps: [ChatMessage.Step]) {
        while rows.count < steps.count {
            let button = OdinButton()
            button.radius = Odin.pt(6)
            let mark = UIImageView()
            mark.isUserInteractionEnabled = false
            let dot = UIView()
            dot.isUserInteractionEnabled = false
            dot.layer.cornerRadius = Odin.pt(2.5)
            let label = UILabel()
            label.isUserInteractionEnabled = false
            label.lineBreakMode = .byTruncatingMiddle
            let diff = UILabel()
            diff.isUserInteractionEnabled = false
            let chevron = UIImageView()
            chevron.isUserInteractionEnabled = false
            chevron.contentMode = .center
            chevron.image = OdinIcon.chevronRight.image(10)
            chevron.tintColor = Odin.Ink.muted.withAlphaComponent(0.65)
            scroll.addSubview(button)
            [mark, dot, label, diff, chevron].forEach { scroll.addSubview($0) }
            rows.append(RowViews(button: button, mark: mark, dot: dot, label: label, diff: diff, chevron: chevron))
        }
        while rows.count > steps.count {
            let row = rows.removeLast()
            [row.button, row.mark, row.dot, row.label, row.diff, row.chevron].forEach { $0.removeFromSuperview() }
        }
        for (index, step) in steps.enumerated() {
            let row = rows[index], now = live && index == steps.count - 1
            let inspectable = step.isInspectable
            let icon: OdinIcon? = if step.failed == true { .alert } else {
                switch step.kind {
                case "edit": .edit
                case "command": .terminal
                case "read": .file
                case "search": .search
                case "subagent": .chat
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

            if let detail = step.detail, (detail.add ?? 0) > 0 || (detail.del ?? 0) > 0 {
                let text = NSMutableAttributedString()
                let font = UIFont.monospacedDigitSystemFont(ofSize: 11 * Odin.scale, weight: .regular)
                if let add = detail.add, add > 0 {
                    text.append(NSAttributedString(string: "+\(add)", attributes: [.font: font, .foregroundColor: UIColor(Tokens.Ink.added)]))
                }
                if let del = detail.del, del > 0 {
                    if text.length > 0 { text.append(NSAttributedString(string: " ", attributes: [.font: font])) }
                    text.append(NSAttributedString(string: "−\(del)", attributes: [.font: font, .foregroundColor: UIColor(Tokens.Ink.removed)]))
                }
                row.diff.attributedText = text
                row.diff.isHidden = false
            } else if let sub = step.subagent {
                let font = UIFont.monospacedDigitSystemFont(ofSize: 11 * Odin.scale, weight: .regular)
                let count = sub.steps?.count ?? 0
                let summary: String
                let color: UIColor
                if sub.status == "failed" {
                    summary = "Failed"
                    color = Odin.Ink.failed
                } else if sub.status == "running" {
                    summary = count > 0 ? "\(count) \(count == 1 ? "step" : "steps")" : "Running"
                    color = Odin.Ink.running
                } else if count > 0 {
                    summary = count == 1 ? "1 step" : "\(count) steps"
                    color = Odin.Ink.muted
                } else {
                    summary = ""
                    color = Odin.Ink.muted
                }
                if summary.isEmpty {
                    row.diff.attributedText = nil
                    row.diff.isHidden = true
                } else {
                    row.diff.attributedText = NSAttributedString(string: summary, attributes: [.font: font, .foregroundColor: color])
                    row.diff.isHidden = false
                }
            } else {
                row.diff.attributedText = nil
                row.diff.isHidden = true
            }

            row.chevron.isHidden = !inspectable
            row.button.isUserInteractionEnabled = inspectable
            row.button.accessibilityLabel = step.label
            row.button.accessibilityIdentifier = inspectable ? "step-detail-\(index)" : nil
            row.button.onTap = inspectable ? { [weak self] in self?.onSelect(step) } : {}
        }
    }

    static func height(count: Int) -> CGFloat { min(limit, CGFloat(count) * rowHeight) }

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
            let y = CGFloat(index) * rowHeight
            let middle = y + rowHeight / 2
            row.button.frame = CGRect(x: Odin.pt(17), y: y, width: max(0, bounds.width - Odin.pt(17)), height: rowHeight)
            let size = row.mark.image?.size ?? .zero
            row.mark.frame = CGRect(x: x - size.width / 2, y: middle - size.height / 2, width: size.width, height: size.height)
            let dot = Odin.pt(5)
            row.dot.frame = CGRect(x: x - dot / 2, y: middle - dot / 2, width: dot, height: dot)
            var right = bounds.width - Odin.pt(4)
            if !row.chevron.isHidden {
                let chev = Odin.pt(12)
                row.chevron.frame = CGRect(x: right - chev, y: middle - chev / 2, width: chev, height: chev)
                right = row.chevron.frame.minX - Odin.pt(4)
            }
            if !row.diff.isHidden {
                row.diff.sizeToFit()
                let w = ceil(row.diff.bounds.width)
                row.diff.frame = CGRect(x: right - w, y: y, width: w, height: rowHeight)
                right = row.diff.frame.minX - Odin.pt(6)
            }
            let labelX = Odin.pt(22)
            row.label.frame = CGRect(x: labelX, y: y, width: max(0, right - labelX), height: rowHeight)
        }
        if total > limit, followed { scroll.contentOffset.y = total - limit }
    }
}
