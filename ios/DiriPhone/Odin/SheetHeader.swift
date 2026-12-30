import UIKit

/// A sheet's name and the button that closes it, like the other sheets have.
@MainActor
final class SheetHeader: UIView {
    static var height: CGFloat { Odin.pt(54) }
    var onClose: () -> Void = {}
    private let title: UILabel, close: OdinButton, line = UIView()

    init(_ words: String, close label: String = "Close") {
        title = UILabel(Odin.font(13.5, .medium), Odin.Ink.text)
        close = OdinButton(.close, 15, label: label)
        super.init(frame: .zero)
        backgroundColor = Odin.Ink.surface1
        title.text = words
        title.accessibilityTraits = .header
        close.reach = 4
        close.accessibilityIdentifier = "sheet-close"
        close.onTap = { [weak self] in self?.onClose() }
        line.backgroundColor = Odin.Ink.border
        for view in [title, close, line] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = Odin.pt(40)
        close.frame = CGRect(x: bounds.width - Odin.pt(8) - side, y: (bounds.height - side) / 2, width: side, height: side)
        title.frame = CGRect(x: Odin.pt(20), y: 0, width: max(0, close.frame.minX - Odin.pt(28)), height: bounds.height)
        line.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
    }
}
