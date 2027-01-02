import UIKit

/// A space's circle: its icon or the first letter of its name, on its colour.
final class SpaceMark: UIView {
    private let letter = UILabel(), glyph = UIImageView()
    private static let diri = UIImage(named: "favicon-96")?.withRenderingMode(.alwaysOriginal)
    private var icon: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        letter.textAlignment = .center
        letter.textColor = .white
        glyph.contentMode = .center
        glyph.tintColor = .white
        for view in [letter, glyph] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ space: Space) {
        icon = space.icon.flatMap { ProjectStyles.glyphs[$0] == nil ? nil : $0 }
        if space.icon == "diri", Self.diri != nil { icon = "diri" }
        letter.text = Self.letter(space.name)
        backgroundColor = icon == "diri" ? .clear : Self.color(space.color)
        setNeedsLayout()
    }

    static func letter(_ name: String) -> String { name.first.map { String($0).uppercased() } ?? "" }
    static func color(_ name: String) -> UIColor { ProjectStyles.color(name) ?? ProjectStyles.color("gray") ?? .gray }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = bounds.height
        layer.cornerRadius = side / 2
        letter.isHidden = icon != nil
        glyph.isHidden = icon == nil
        letter.frame = bounds
        letter.font = .systemFont(ofSize: side * 0.56, weight: .semibold)
        glyph.frame = bounds
        glyph.contentMode = icon == "diri" ? .scaleAspectFit : .center
        glyph.image = icon == "diri" ? Self.diri : icon.flatMap { ProjectStyles.glyph($0, side: (side * 0.64).rounded()) }
    }

    /// The same circle for a menu, which only takes images.
    static func image(_ space: Space, side: CGFloat = 20, traits: UITraitCollection) -> UIImage {
        let mark = SpaceMark(frame: CGRect(x: 0, y: 0, width: side, height: side))
        mark.set(space)
        mark.layoutIfNeeded()
        return UIGraphicsImageRenderer(size: mark.bounds.size).image { context in
            traits.performAsCurrent { mark.layer.render(in: context.cgContext) }
        }.withRenderingMode(.alwaysOriginal)
    }
}

/// The spaces at the foot of the sidebar, as on the Mac: a circle each, and
/// the open one's name.
@MainActor
final class SpacesRow: UIView {
    var onTap: (String) -> Void = { _ in }
    var menu: (String) -> UIMenu = { _ in UIMenu() }
    /// Which one is open, by its place; between two while a page is under way.
    var place: CGFloat = 0 { didSet { if place != oldValue { arrange() } } }
    /// Where the first circle's middle is, in line with the tiles above.
    static var inset: CGFloat { Odin.pt(17) }

    private var items: [String: SpaceItem] = [:]
    private var order: [String] = []

    func show(_ spaces: [Space], calls: [Int: SidebarOutline.Call]) {
        let ids = spaces.map(\.id)
        if ids != order {
            for (id, item) in items where !ids.contains(id) {
                item.removeFromSuperview()
                items[id] = nil
            }
            order = ids
        }
        for (place, space) in spaces.enumerated() {
            let item = items[space.id] ?? make(space.id)
            item.show(space, call: calls[place])
        }
        accessibilityElements = order.compactMap { items[$0] }
        arrange()
    }

    private func make(_ id: String) -> SpaceItem {
        let item = SpaceItem(frame: .zero)
        item.onTap = { [weak self] in self?.onTap(id) }
        item.opens { [weak self] in self?.menu(id) ?? UIMenu() }
        item.accessibilityIdentifier = "space-" + id
        items[id] = item
        addSubview(item)
        return item
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        arrange()
    }

    private func arrange() {
        guard !order.isEmpty, bounds.width > 0 else { return }
        // The circles close up before the open one's name has no room.
        let least = Odin.pt(56), count = CGFloat(order.count)
        let pitch = min(Odin.pt(36), max(Odin.pt(24), (bounds.width - least) / count))
        let room = max(0, bounds.width - pitch * count)
        var x: CGFloat = 0
        for (index, id) in order.enumerated() {
            guard let item = items[id] else { continue }
            let open = max(0, 1 - abs(CGFloat(index) - place))
            let named = min(item.nameRoom(pitch), room)
            item.open = open
            item.pitch = pitch
            item.frame = CGRect(x: x, y: (bounds.height - Odin.pt(34)) / 2, width: pitch + named * open, height: Odin.pt(34))
            item.layoutIfNeeded()
            x = item.frame.maxX
        }
    }
}

/// One of them.
private final class SpaceItem: OdinButton {
    private let mark = SpaceMark(), name = UILabel(Odin.font(13, .medium), Odin.Ink.text), dot = UIView(), clip = UIView()
    private var call: SidebarOutline.Call?
    var pitch: CGFloat = 0
    var open: CGFloat = 0 {
        didSet {
            mark.alpha = 0.5 + 0.5 * open
            name.alpha = open
            dot.alpha = 1 - open
            accessibilityTraits = open > 0.5 ? [.button, .selected] : .button
            accessibilityHint = open > 0.5 ? "Edits this space" : nil
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clip.clipsToBounds = true
        clip.isUserInteractionEnabled = false
        dot.isUserInteractionEnabled = false
        clip.addSubview(name)
        for view in [mark, clip, dot] as [UIView] { addSubview(view) }
    }

    func show(_ space: Space, call: SidebarOutline.Call?) {
        mark.set(space)
        name.text = space.name
        accessibilityLabel = space.name
        self.call = call
        dot.isHidden = call == nil
        dot.backgroundColor = call == .needsYou ? Odin.Ink.asks : Odin.Ink.running
        accessibilityValue = switch call {
        case .needsYou: "Needs you"
        case .finished: "Finished"
        case nil: nil
        }
        setNeedsLayout()
    }

    private static var side: CGFloat { Odin.pt(19) }
    private var nameWidth: CGFloat { ceil(name.intrinsicContentSize.width) }
    private func nameStart(_ pitch: CGFloat) -> CGFloat { pitch / 2 + Self.side / 2 + Odin.pt(6) }
    /// What the name takes beside the circle's own place.
    func nameRoom(_ pitch: CGFloat) -> CGFloat { max(0, nameStart(pitch) + nameWidth + Odin.pt(8) - pitch) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = Self.side, middle = CGPoint(x: pitch / 2, y: bounds.height / 2)
        mark.bounds.size = CGSize(width: side, height: side)
        mark.center = middle
        let start = nameStart(pitch)
        clip.frame = CGRect(x: start, y: 0, width: max(0, bounds.width - start - Odin.pt(6)), height: bounds.height)
        // Uncovered as its place opens; cut short only when there is no room for all of it.
        name.frame = CGRect(x: 0, y: 0, width: open < 1 ? nameWidth : clip.bounds.width, height: bounds.height)
        let call = Odin.pt(7)
        dot.bounds.size = CGSize(width: call, height: call)
        dot.layer.cornerRadius = call / 2
        dot.center = CGPoint(x: middle.x + side * 0.39, y: middle.y - side * 0.39)
    }
}
