import UIKit

/// The model a message goes to, as the Mac's composer says it: the agent's
/// logo, the name, and quieter, its version and level. The words are the
/// button: tapping them opens the menu.
/// Laid out as `draw_model_chip` in `diri-odin/src/model_line.odin`.
final class ModelButton: OdinButton {
    private let mark = UIImageView()
    private let name = UILabel(Odin.font(13), Odin.Ink.secondary), version = UILabel(Odin.font(13), Odin.Ink.muted)
    private let level = UILabel(Odin.font(13), Odin.Ink.muted)
    private static let lead: CGFloat = 21, versionGap: CGFloat = 5, levelGap: CGFloat = 9

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsMenuAsPrimaryAction = true
        preferredMenuElementOrder = .fixed
        pressedFill = .clear
        mark.contentMode = .center
        for view in [mark, name, version, level] as [UIView] { view.isUserInteractionEnabled = false; addSubview(view) }
    }

    /// `level` is what it runs at, then a speed that costs more, if any.
    func set(_ title: ModelTitle, level words: [String], image: UIImage?, tint: UIColor) {
        mark.image = image
        mark.tintColor = tint
        name.text = title.name
        version.text = title.version
        level.text = words.joined(separator: "  ")
        accessibilityLabel = ([title.text] + words).joined(separator: ", ")
        setNeedsLayout()
    }

    private func width(_ label: UILabel, after gap: CGFloat) -> CGFloat {
        label.text?.isEmpty == false ? Odin.pt(gap) + ceil(label.intrinsicContentSize.width) : 0
    }

    private var titleWidth: CGFloat { ceil(name.intrinsicContentSize.width) + width(version, after: Self.versionGap) }
    /// With its level, and without.
    var fit: CGFloat { least + width(level, after: Self.levelGap) }
    var least: CGFloat { Odin.pt(Self.lead) + titleWidth }

    override func paint() {
        super.paint()
        let lit = isHighlighted || pointerOver
        name.textColor = lit ? Odin.Ink.text : Odin.Ink.secondary
        for label in [version, level] { label.textColor = lit ? Odin.Ink.secondary : Odin.Ink.muted }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height, side = Odin.pt(14)
        mark.frame = CGRect(x: 0, y: (height - side) / 2, width: side, height: side)
        // The name says more than the version, where there is not room for both.
        version.isHidden = bounds.width + 0.5 < least
        let versionWidth = version.isHidden ? 0 : width(version, after: Self.versionGap), levelWidth = width(level, after: Self.levelGap)
        // The level goes whole or not at all: half a word says the wrong one.
        level.isHidden = bounds.width + 0.5 < fit
        let room = bounds.width - Odin.pt(Self.lead) - versionWidth - (level.isHidden ? 0 : levelWidth)
        name.frame = CGRect(x: Odin.pt(Self.lead), y: 0, width: max(0, min(room, ceil(name.intrinsicContentSize.width))), height: height)
        version.frame = CGRect(x: name.frame.maxX + Odin.pt(Self.versionGap), y: 0, width: max(0, versionWidth - Odin.pt(Self.versionGap)), height: height)
        level.frame = CGRect(x: name.frame.maxX + versionWidth + Odin.pt(Self.levelGap), y: 0, width: max(0, levelWidth - Odin.pt(Self.levelGap)), height: height)
    }
}

/// The permission beside it: a word, shorter where the row is short of room.
final class PermissionButton: OdinButton {
    private let words = UILabel(Odin.font(13), Odin.Ink.secondary)
    private(set) var mode = PermissionMode.full

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsMenuAsPrimaryAction = true
        preferredMenuElementOrder = .fixed
        pressedFill = .clear
        words.isUserInteractionEnabled = false
        accessibilityLabel = "Permissions"
        addSubview(words)
    }

    func set(_ mode: PermissionMode) {
        self.mode = mode
        accessibilityValue = mode.title
        setNeedsLayout()
    }

    private func width(_ text: String) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: words.font!]).width) }
    var fit: CGFloat { width(mode.title) }
    var least: CGFloat { width(mode.short) }

    override func paint() {
        super.paint()
        words.textColor = isHighlighted || pointerOver ? Odin.Ink.text : Odin.Ink.secondary
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        words.text = bounds.width + 0.5 < fit ? mode.short : mode.title
        words.frame = bounds
    }
}
