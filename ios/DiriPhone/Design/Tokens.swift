import SwiftUI

/// A direct port of `diri-ui/src/tokens.rs`.
///
/// Every value here has a counterpart in the desktop app, and the point is that
/// they stay identical: the sidebar is meant to read as the same surface on
/// both, so a colour invented here would be a bug even if it looked fine. When
/// the Rust tokens move, these move with them.
enum Tokens {}

// MARK: - Colour

extension Color {
    /// `rgba_f32` — the desktop authors colour in normalized channels, so the
    /// literals below can be transcribed rather than converted (and diffed
    /// against the Rust file by eye).
    init(f32 red: Double, _ green: Double, _ blue: Double, _ alpha: Double = 1.0) {
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

extension Tokens {
    /// Diri Odin's neutral theme (`theme_dark` / `theme_light` in
    /// `fluid_system.odin`), or the open space's own look. It follows the system appearance. Terminals keep
    /// their own dark palette, so their screens pin the dark half.
    enum Ink {
        static let primary = dynamic(.text, light: 0x111111, dark: 0xF5F5F7)
        static let secondary = dynamic(.secondary, light: 0x48484D, dark: 0xBDBDC2)
        static let tertiary = dynamic(.muted, light: 0x63636A, dark: 0x8E8E93)
        static let background = dynamic(.page, light: 0xFFFFFF, dark: 0x161617)
        /// Message bubbles and code.
        static let surface = dynamic(.card, light: 0xF2F2F4, dark: 0x1E1E20)
        static let floatingSurface = dynamic(.raised, light: 0xFFFFFF, dark: 0x252528)
        static let floatingStroke = hairline
        static let hairline = Color(uiColor: Palette.Ink.border.color(UIColor(white: 0, alpha: 0.10), UIColor(white: 1, alpha: 0.10)))
        /// Text on a `primary` fill.
        static let onPrimary = dynamic(.onPrimary, light: 0xFFFFFF, dark: 0x0F0F10)

        static let added = dynamic(light: 0x1A7F37, dark: 0x4ADE80)
        static let removed = dynamic(light: 0xC4312A, dark: 0xF87171)

        static let attention = dynamic(.waiting, light: 0xB45309, dark: 0xFBBF24)
        static let danger = Color(f32: 0.961, 0.271, 0.227)
        static let fresh = Color(f32: 0.204, 0.780, 0.349)
        static let genericWorking = Color(f32: 0.541, 0.561, 0.596)

        static let clay = Color(f32: 0.851, 0.467, 0.341)
        static let geminiBlue = Color(f32: 0.306, 0.510, 0.933)
    }

    /// `Fill` — row backgrounds, expressed as opacities on `primary`.
    enum Fill {
        static let hover = 0.06
        static let multiSelected = 0.08
        static let selected = 0.10
        static let subtle = 0.06
    }

    /// `Radius`.
    enum Radius {
        static let chip: CGFloat = 5
        static let badge: CGFloat = 6
        static let row: CGFloat = 7
        static let card: CGFloat = 10
        static let panel: CGFloat = 12
    }

    /// `Space`.
    enum Space {
        static let indent: CGFloat = 12
        static let rowH: CGFloat = 8
        static let inset: CGFloat = 10
    }

    /// `Metrics`, with one deliberate departure.
    enum Metrics {
        /// The desktop row is 28pt, which is a mouse target. A finger needs 44,
        /// so the row grows and everything inside it keeps its desktop size —
        /// the type, the glyph, the indent and the corner radius are all
        /// unchanged, so the row reads identically and simply breathes more.
        static let rowHeight: CGFloat = 44
        /// What the desktop uses, kept so the deviation above stays visible and
        /// the ratio is available to anything that needs to reason about it.
        static let desktopRowHeight: CGFloat = 28
        static let glyph: CGFloat = 16
        static let sectionHeader: CGFloat = 28
    }

    /// `Typo`. Sizes are points and match the desktop exactly.
    enum Typo {
        static let meta = Font.system(size: 11, weight: .medium)
        static let sectionHeader = Font.system(size: 11, weight: .semibold)
        static let row = Font.system(size: 13, weight: .regular)
        static let rowEmphasized = Font.system(size: 13, weight: .medium)
        static let title = Font.system(size: 13, weight: .semibold)
        static let displayTitle = Font.system(size: 15, weight: .semibold)
        static let metaMono = Font.system(size: 11, weight: .medium, design: .monospaced)
        static let terminal = Font.system(size: 11, weight: .regular, design: .monospaced)
    }

    /// `Motion`. The desktop describes springs as (response, dampingFraction),
    /// which is exactly SwiftUI's `.spring(response:dampingFraction:)`.
    enum Motion {
        static let snap = Animation.spring(response: 0.32, dampingFraction: 0.74)
        static let pop = Animation.spring(response: 0.40, dampingFraction: 0.60)
        static let settle = Animation.spring(response: 0.55, dampingFraction: 0.82)
        static let rowSelect = Animation.easeOut(duration: 0.16)
        static let overlayFade = Animation.easeInOut(duration: 0.12)
    }
}

private func dynamic(_ ink: Palette.Ink? = nil, light: UInt32, dark: UInt32) -> Color {
    func color(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    guard let ink else { return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? color(dark) : color(light) }) }
    return Color(uiColor: ink.color(color(light), color(dark)))
}

// MARK: - Row fill

/// `RowFill` — which background a row is wearing.
enum RowFill {
    case selected
    case multiSelected
    case pressed
    case clear

    var color: Color {
        switch self {
        case .selected: Tokens.Ink.primary.opacity(Tokens.Fill.selected)
        case .multiSelected: Tokens.Ink.primary.opacity(Tokens.Fill.multiSelected)
        // The desktop's hover has no touch equivalent; the press highlight
        // borrows its opacity so a finger-down looks like a cursor-over.
        case .pressed: Tokens.Ink.primary.opacity(Tokens.Fill.hover)
        case .clear: .clear
        }
    }
}
