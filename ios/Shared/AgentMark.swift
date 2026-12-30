import SwiftUI

/// The agent's mark, or a plain one, as the sidebar has them.
struct AgentMark: View {
    let kind: String
    var size: CGFloat = 16
    var color: Color?

    var body: some View {
        if let mark = AgentKind(id: kind).brandMark {
            BrandMarkView(kind: mark, size: size, color: color ?? Self.tint(mark))
        } else {
            OdinGlyph(icon: kind == AgentKind.shell.id ? .terminal : .chat, size: size, color: color ?? Tokens.Ink.tertiary)
        }
    }

    private static func tint(_ mark: BrandMarkKind) -> Color {
        switch mark {
        case .claude: Tokens.Ink.clay
        case .gemini: Tokens.Ink.geminiBlue
        default: Tokens.Ink.primary
        }
    }
}

/// One of Odin's icons, stroked as `OdinIcon.image` strokes it.
struct OdinGlyph: View {
    let icon: OdinIcon
    var size: CGFloat = 16
    var color: Color = Tokens.Ink.secondary

    var body: some View {
        Canvas { context, _ in
            let pad = size * 0.08, box = size - pad * 2
            context.translateBy(x: pad, y: pad)
            for path in icon.paths {
                context.stroke(Path(SVGPath.cgPath(from: path, size: box)), with: .color(color),
                               style: StrokeStyle(lineWidth: 1.9 * box / 24, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
