import UIKit

/// Quoted words behind a thin bar, cut after a few lines: in the message being
/// written, where ✕ takes them out, and in a sent one. A comment on the
/// changes looks the same, under the lines it is about.
final class QuoteBlock: UIView {
    /// What decides how tall it is.
    struct Look: Equatable {
        var text: String
        /// What the agent knows it by, when there is more to tell apart.
        var number: Int?
        /// Where a comment is: "client.ts, line 12".
        var place: String?
        /// 0 shows all of it.
        var lines = 2
        var removable = false
    }

    var onRemove: () -> Void = {}
    var onTap: () -> Void = {}
    private(set) var look = Look(text: "")
    private let bar = UIView(), number = UILabel(Odin.font(11, .medium), Odin.Ink.muted), words = UILabel(Odin.font(13), Odin.Ink.secondary, lines: 0)
    private let place = UILabel(Odin.font(11, .medium), Odin.Ink.muted)
    private let remove = OdinButton(.close, 10, label: "Remove quote")

    override init(frame: CGRect) {
        super.init(frame: frame)
        bar.backgroundColor = Odin.Ink.borderStrong
        words.lineBreakMode = .byTruncatingTail
        number.isAccessibilityElement = false
        place.isAccessibilityElement = false
        place.lineBreakMode = .byTruncatingMiddle
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        remove.reach = 12
        remove.accessibilityIdentifier = "quote-remove"
        remove.onTap = { [weak self] in self?.onRemove() }
        for view in [bar, number, place, words, remove] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped() { if look.place != nil { onTap() } }

    func set(_ look: Look) {
        self.look = look
        words.font = Odin.font(13)
        words.numberOfLines = look.lines
        words.text = look.text
        words.accessibilityLabel = look.place.map { "Comment on \($0): \(look.text)" } ?? "Quote: " + look.text
        words.accessibilityIdentifier = look.place == nil ? "quote" : "comment"
        words.accessibilityTraits = look.place == nil ? .staticText : .button
        place.font = Odin.font(11, .medium)
        place.text = look.place
        remove.accessibilityLabel = look.place == nil ? "Remove quote" : "Remove comment"
        remove.accessibilityIdentifier = look.place == nil ? "quote-remove" : "comment-remove"
        number.font = Odin.font(11, .medium)
        number.text = look.number.map(String.init)
        remove.isHidden = !look.removable
        setNeedsLayout()
    }

    private static let measuring = UILabel()
    private static func lead(_ look: Look) -> CGFloat { Odin.pt(look.number == nil ? 10 : 24) }
    private static func head(_ look: Look) -> CGFloat { look.place == nil ? 0 : ceil(Odin.font(11, .medium).lineHeight) + Odin.pt(1) }
    private static func tail(_ look: Look) -> CGFloat { look.removable ? Odin.pt(26) : 0 }

    static func size(_ look: Look, width: CGFloat) -> CGSize {
        let label = measuring
        label.font = Odin.font(13)
        label.numberOfLines = look.lines
        label.lineBreakMode = .byTruncatingTail
        label.text = look.text
        let around = lead(look) + tail(look)
        let fit = label.sizeThatFits(CGSize(width: max(0, width - around), height: .greatestFiniteMagnitude))
        return CGSize(width: look.place == nil ? min(width, ceil(fit.width) + around) : width,
                      height: max(head(look) + ceil(fit.height), Odin.pt(18)))
    }

    /// Whether some of it does not show.
    static func isCut(_ look: Look, width: CGFloat) -> Bool {
        guard look.lines > 0 else { return false }
        var whole = look
        whole.lines = 0
        return size(whole, width: width).height > size(look, width: width).height + 0.5
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let lead = QuoteBlock.lead(look), line = Odin.pt(18), thin = Odin.pt(2)
        bar.frame = CGRect(x: 0, y: Odin.pt(1), width: thin, height: max(0, bounds.height - Odin.pt(2)))
        bar.layer.cornerRadius = thin / 2
        number.frame = CGRect(x: Odin.pt(10), y: 0, width: Odin.pt(13), height: ceil(words.font.lineHeight))
        let head = QuoteBlock.head(look), wide = max(0, bounds.width - lead - QuoteBlock.tail(look))
        place.frame = CGRect(x: lead, y: 0, width: wide, height: head)
        words.frame = CGRect(x: lead, y: head, width: wide, height: bounds.height - head)
        remove.frame = CGRect(x: bounds.width - line, y: 0, width: line, height: line)
    }
}
