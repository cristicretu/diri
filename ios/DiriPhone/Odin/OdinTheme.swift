import Observation
import UIKit

/// Diri Odin's look, read from `fluid_system.odin`. Sizes are written as the
/// desktop writes them and go through `pt`, which is the only place the phone
/// differs: everything is one fifth larger, so a 35 pt mouse row is a 42 pt
/// touch row and nothing changes in proportion.
enum Odin {
    @MainActor static var scale: CGFloat = 1.2

    /// Follows the person's text size, within what the layout can hold.
    @MainActor static func adopt(_ category: UIContentSizeCategory) {
        let text = UIFontMetrics(forTextStyle: .body).scaledValue(for: 100, compatibleWith: UITraitCollection(preferredContentSizeCategory: category)) / 100
        scale = 1.2 * min(max(text, 0.9), 1.45)
    }

    @MainActor static func pt(_ value: CGFloat) -> CGFloat { (value * scale * 3).rounded() / 3 }

    @MainActor static func font(_ size: CGFloat, _ weight: UIFont.Weight = .regular) -> UIFont {
        .systemFont(ofSize: size * scale, weight: weight)
    }

    @MainActor static func mono(_ size: CGFloat, _ weight: UIFont.Weight = .regular) -> UIFont {
        .monospacedSystemFont(ofSize: size * scale, weight: weight)
    }

    /// The desktop's type sizes.
    static let body: CGFloat = 14.5
    static let row: CGFloat = 14
    static let caption: CGFloat = 12.5

    enum Ink {
        static let surface0 = ink(.side, 0xF2F2F4, 0x0F0F10)
        static let surface1 = ink(.page, 0xFFFFFF, 0x161617)
        static let surface2 = ink(.card, 0xF7F7F9, 0x1E1E20)
        static let surface3 = ink(.raised, 0xFFFFFF, 0x252528)
        /// The composer sits on white in light and on surface 2 in dark.
        static let field = ink(.field, 0xFFFFFF, 0x1E1E20)
        static let border = veil(.border, light: 0.085, dark: 0.09)
        static let borderStrong = veil(.borderStrong, light: 0.16, dark: 0.17)
        static let hover = veil(.hover, light: 0.055, dark: 0.06)
        static let active = veil(.active, light: 0.095, dark: 0.11)
        static let tile = veil(.tile, light: 0.08, dark: 0.10)
        static let text = ink(.text, 0x111111, 0xF5F5F7)
        static let secondary = ink(.secondary, 0x48484D, 0xBDBDC2)
        static let muted = ink(.muted, 0x63636A, 0x8E8E93)
        static let primary = ink(.primary, 0x171717, 0xF5F5F7)
        static let onPrimary = ink(.onPrimary, 0xFFFFFF, 0x0F0F10)
        static let running = ink(.running, 0x22C55E, 0x4ADE80)
        /// Text needs more contrast on white than the desktop's amber dot has.
        static let waiting = ink(.waiting, 0xB45309, 0xFBBF24)
        /// The Mac's amber, for a mark that holds no words.
        static let asks = ink(.asks, 0xF59E0B, 0xFBBF24)
        static let failed = ink(.failed, 0xDC2626, 0xF87171)
        static let keyword = ink(.keyword, 0x8738BD, 0xC791F5)
        static let string = ink(.string, 0x1C8040, 0x8FD69E)
        static let number = ink(.number, 0xB85C14, 0xEDB873)
        static let type = ink(.type, 0x1A6BB8, 0x85C7F7)
        static let function = ink(.function, 0x8C5C05, 0xF2D48C)
        static let link = ink(.link, 0x1F70DB, 0x75B8FC)
        static let claude = UIColor(red: 0.85, green: 0.47, blue: 0.34, alpha: 1)
        static let gemini = UIColor(red: 0.31, green: 0.56, blue: 0.98, alpha: 1)
    }

    /// The phone's own colours. A space with a look of its own has others
    /// (`Space.swift`), which take their place wherever it is worn.
    private static func ink(_ ink: Palette.Ink, _ light: UInt32, _ dark: UInt32) -> UIColor {
        func color(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return ink.color(color(light), color(dark))
    }

    private static func veil(_ ink: Palette.Ink, light: CGFloat, dark: CGFloat) -> UIColor {
        ink.color(UIColor(white: 0, alpha: light), UIColor(white: 1, alpha: dark))
    }

    /// Moves on the desktop's spring, from wherever an earlier one had it.
    @MainActor static func animate(_ settling: TimeInterval = 0.28, _ changes: @escaping () -> Void, done: (() -> Void)? = nil) {
        guard !UIAccessibility.isReduceMotionEnabled else { changes(); done?(); return }
        let animator = Spring(settling: settling).animator()
        animator.addAnimations(changes)
        if let done { animator.addCompletion { _ in done() } }
        animator.startAnimation()
    }
}

extension UIColor {
    /// Part of the way to another colour. Both are plain ones.
    func mixed(with other: UIColor, _ share: CGFloat) -> UIColor {
        var a: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0), b = a
        getRed(&a.0, green: &a.1, blue: &a.2, alpha: &a.3)
        other.getRed(&b.0, green: &b.1, blue: &b.2, alpha: &b.3)
        let t = min(max(share, 0), 1)
        return UIColor(red: a.0 + (b.0 - a.0) * t, green: a.1 + (b.1 - a.1) * t, blue: a.2 + (b.2 - a.2) * t, alpha: a.3 + (b.3 - a.3) * t)
    }
}

/// Light or dark as the person has the phone, whatever a space's look makes of a window.
@MainActor
enum Appearance {
    static func system(_ view: UIView) -> UIUserInterfaceStyle {
        view.window?.windowScene?.traitCollection.userInterfaceStyle ?? UITraitCollection.current.userInterfaceStyle
    }
}

// MARK: - Icons

extension OdinIcon {
    /// A template image, `size` desktop points square.
    @MainActor func image(_ size: CGFloat) -> UIImage {
        let side = Odin.pt(size)
        return IconCache.image("\(rawValue)-\(side)") {
            UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
                let pad = side * 0.08, box = side - pad * 2
                context.cgContext.translateBy(x: pad, y: pad)
                context.cgContext.setLineWidth((self == .settings ? 1.75 : 1.9) * box / 24)
                context.cgContext.setLineCap(.round)
                context.cgContext.setLineJoin(.round)
                for path in paths {
                    context.cgContext.addPath(SVGPath.cgPath(from: path, size: box))
                    context.cgContext.strokePath()
                }
            }.withRenderingMode(.alwaysTemplate)
        }
    }
}

extension OdinLogo {
    @MainActor func image(_ size: CGFloat) -> UIImage {
        let side = Odin.pt(size)
        return IconCache.image("logo-\(rawValue)-\(side)") {
            UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
                let pad = side * 0.06
                context.cgContext.translateBy(x: pad, y: pad)
                for path in paths {
                    context.cgContext.addPath(SVGPath.cgPath(from: path, viewBox: box, size: side - pad * 2))
                    context.cgContext.fillPath(using: evenOdd ? .evenOdd : .winding)
                }
            }.withRenderingMode(.alwaysTemplate)
        }
    }

    var tint: UIColor {
        switch self {
        case .claude: Odin.Ink.claude
        case .gemini: Odin.Ink.gemini
        default: Odin.Ink.text
        }
    }

    init?(kind: String) {
        switch kind {
        case "claude-code", "claude": self = .claude
        case "codex", "openai": self = .openAI
        case "gemini": self = .gemini
        case "opencode": self = .openCode
        default: return nil
        }
    }
}

extension SessionRecord {
    /// Its model, as the Mac's picker writes it.
    var modelTitle: ModelTitle? { model.map { ModelTitle($0.label, id: $0.id, provider: effectiveKind.id) } }

    /// The mark in front of a row or a reply.
    @MainActor func mark(_ size: CGFloat) -> (image: UIImage, tint: UIColor) {
        if let logo = OdinLogo(kind: effectiveKind.id) { return (logo.image(size), logo.tint) }
        let icon: OdinIcon = isNote ? .file : effectiveKind.id == AgentKind.shell.id ? .terminal : .chat
        return (icon.image(size), Odin.Ink.muted)
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (cwd as NSString).lastPathComponent : trimmed
    }
}

@MainActor
enum IconCache {
    static var images: [String: UIImage] = [:]
    static func image(_ key: String, _ make: () -> UIImage) -> UIImage {
        if let image = images[key] { return image }
        let image = make()
        images[key] = image
        return image
    }
}

// MARK: - Small views

/// The 3×3 loader of `sidebar_g.odin`: each dot brightens on its own phase.
final class LoaderView: UIView {
    private static let phases: [Double] = [0, 0.7, 1.4, 4.9, 2.8, 2.1, 4.2, 3.5, 2.8]
    private let dots = (0 ..< 9).map { _ in CALayer() }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        dots.forEach { layer.addSublayer($0) }
        NotificationCenter.default.addObserver(self, selector: #selector(restart), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: Odin.pt(8.8 * 0.86), height: Odin.pt(8.8 * 0.86)) }

    override func layoutSubviews() {
        super.layoutSubviews()
        let k = Odin.scale * 0.86, dot = 2 * k, step = 3.4 * k
        let origin = CGPoint(x: (bounds.width - 8.8 * k) / 2, y: (bounds.height - 8.8 * k) / 2)
        for (index, layer) in dots.enumerated() {
            layer.frame = CGRect(x: origin.x + CGFloat(index % 3) * step, y: origin.y + CGFloat(index / 3) * step, width: dot, height: dot)
            layer.cornerRadius = 0.65 * k
        }
        paint()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        restart()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        paint()
    }

    private func paint() {
        dots.forEach { $0.backgroundColor = Odin.Ink.text.resolvedColor(with: traitCollection).cgColor }
    }

    /// Core Animation drives the wave, so a working row costs the app nothing.
    @objc func restart() {
        for (index, layer) in dots.enumerated() {
            layer.removeAllAnimations()
            func level(_ t: Double) -> Double {
                let w = 0.5 + 0.5 * sin(t - Self.phases[index] * 0.85)
                return 0.18 + 0.82 * w * w
            }
            guard window != nil, !UIAccessibility.isReduceMotionEnabled else { layer.opacity = Float(level(2)); continue }
            let wave = CAKeyframeAnimation(keyPath: "opacity")
            wave.values = (0 ... 24).map { level(Double($0) / 24 * 2 * .pi) }
            wave.duration = 1.1
            wave.repeatCount = .infinity
            wave.beginTime = 1
            layer.add(wave, forKey: "wave")
        }
    }
}

/// A button that only dims and fills when pressed, like a desktop hover.
class OdinButton: UIButton {
    var fill: UIColor = .clear { didSet { paint() } }
    var pressedFill: UIColor = Odin.Ink.hover { didSet { paint() } }
    var radius: CGFloat?
    /// Grows the touch area without growing the drawing.
    var reach: CGFloat = 0
    var onTap: (() -> Void)?

    /// Under a pointer, it shows what pressing it would.
    var pointerOver = false { didSet { if pointerOver != oldValue { paint() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered)))
    }

    @objc private func hovered(_ hover: UIHoverGestureRecognizer) {
        pointerOver = hover.state == .began || hover.state == .changed
    }

    convenience init(_ icon: OdinIcon, _ size: CGFloat, label: String) {
        self.init(frame: .zero)
        setImage(icon.image(size), for: .normal)
        adjustsImageWhenHighlighted = false
        tintColor = Odin.Ink.secondary
        accessibilityLabel = label
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// A menu worked out when it opens. Giving a button a new menu closes the
    /// one on screen, and the list behind it changes all the time.
    func opens(_ build: @escaping () -> UIMenu) {
        menu = UIMenu(children: [UIDeferredMenuElement.uncached { done in
            MainActor.assumeIsolated { done(build().children) }
        }])
    }

    override var isHighlighted: Bool { didSet { paint() } }
    override var isEnabled: Bool { didSet { alpha = isEnabled ? 1 : 0.4 } }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = radius ?? bounds.height / 2
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -reach, dy: -reach).contains(point)
    }

    func paint() {
        if fill == .clear {
            backgroundColor = isHighlighted || pointerOver ? pressedFill : .clear
        } else {
            backgroundColor = fill
            alpha = !isEnabled ? 0.4 : isHighlighted ? 0.8 : 1
        }
    }
}

/// A hairline that keeps its colour through appearance changes.
final class BorderedView: UIView {
    var border: UIColor = Odin.Ink.border { didSet { paint() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        layer.borderWidth = 1 / UIScreen.main.scale * 2
        paint()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        paint()
    }

    private func paint() { layer.borderColor = border.resolvedColor(with: traitCollection).cgColor }
}

extension UILabel {
    convenience init(_ font: UIFont, _ color: UIColor, lines: Int = 1) {
        self.init(frame: .zero)
        self.font = font
        textColor = color
        numberOfLines = lines
    }
}

// MARK: - Observation

/// Runs `body` now and again whenever anything it read changes.
@MainActor
final class Follower {
    private var body: (() -> Void)?

    func follow(_ body: @escaping () -> Void) {
        self.body = body
        run()
    }

    func stop() { body = nil }

    private func run() {
        guard let body else { return }
        withObservationTracking(body) { [weak self] in
            Task { @MainActor in self?.run() }
        }
    }
}
