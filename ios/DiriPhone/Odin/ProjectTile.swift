import Observation
import UIKit

/// How a project's tile looks, as chosen or found on the Mac.
enum ProjectLook: Equatable {
    case letter
    case picture(UIImage)
    case style(glyph: String?, color: UIColor?)

    var isLetter: Bool { if case .letter = self { true } else { false } }
}

/// The glyphs (Lucide, ISC) and colours a project can wear, under the names
/// the Mac keeps them by (`project_style.odin`).
enum ProjectStyles {
    static func color(_ name: String) -> UIColor? { made[name] }

    /// Made once: two colours that follow the theme are equal only when they
    /// are the same object, and a row asks whether its look changed.
    private static let made = colors.mapValues { light, dark in
        func color(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return UIColor { $0.userInterfaceStyle == .dark ? color(dark) : color(light) }
    }

    /// Drawn `side` points square, to be tinted.
    @MainActor static func glyph(_ name: String, side: CGFloat) -> UIImage? {
        guard let path = glyphs[name] else { return nil }
        return IconCache.image("project-\(name)-\(side)") {
            UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
                context.cgContext.setLineWidth(2 * side / 24)
                context.cgContext.setLineCap(.round)
                context.cgContext.setLineJoin(.round)
                context.cgContext.addPath(SVGPath.cgPath(from: path, size: side))
                context.cgContext.strokePath()
            }.withRenderingMode(.alwaysTemplate)
        }
    }

    static let colors: [String: (light: UInt32, dark: UInt32)] = [
        "gray": (0x7C818A, 0x666B74),
        "red": (0xDF5450, 0xC4473F),
        "orange": (0xE3782F, 0xC86726),
        "yellow": (0xC9940F, 0xAD800E),
        "green": (0x3E9E5B, 0x34874D),
        "teal": (0x2A9A96, 0x248481),
        "blue": (0x3B7FDE, 0x336EC2),
        "indigo": (0x5C68D0, 0x505BB6),
        "purple": (0x9660CC, 0x8253B2),
        "pink": (0xD5548C, 0xBA497A),
    ]

    /// In the Mac's order, for choosing one.
    static let colorNames = [
        "gray", "red", "orange", "yellow", "green", "teal", "blue", "indigo", "purple", "pink",
    ]

    static let glyphNames = [
        "folder", "briefcase", "money", "wallet", "chart", "building", "mail", "calendar", "code", "terminal", "database",
        "chip", "bug", "robot", "cloud", "globe", "book", "school", "pen", "lightbulb", "brain", "flask", "puzzle", "target",
        "palette", "image", "camera", "film", "music", "headphones", "gamepad", "phone", "chat", "people", "bell", "lock",
        "key", "shield", "wrench", "flag", "home", "cart", "gift", "coffee", "food", "heart", "star", "trophy", "rocket",
        "plane", "map", "mountain", "leaf", "bolt", "anchor", "paw",
    ]

    static let glyphs: [String: String] = [
        "folder": "M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z",
        "briefcase": "M16 20V4a2 2 0 0 0-2-2h-4a2 2 0 0 0-2 2v16 M4 6h16a2 2 0 0 1 2 2v10a2 2 0 0 1 -2 2h-16a2 2 0 0 1 -2 -2v-10a2 2 0 0 1 2 -2Z",
        "money": "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0Z M16 8h-6a2 2 0 1 0 0 4h4a2 2 0 1 1 0 4H8 M12 18V6",
        "wallet": "M19 7V4a1 1 0 0 0-1-1H5a2 2 0 0 0 0 4h15a1 1 0 0 1 1 1v4h-3a2 2 0 0 0 0 4h3a1 1 0 0 0 1-1v-2a1 1 0 0 0-1-1 M3 5v14a2 2 0 0 0 2 2h15a1 1 0 0 0 1-1v-4",
        "chart": "M3 3v16a2 2 0 0 0 2 2h16 M19 9l-5 5-4-4-3 3",
        "building": "M10 12h4 M10 8h4 M14 21v-3a2 2 0 0 0-4 0v3 M6 10H4a2 2 0 0 0-2 2v7a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2V9a2 2 0 0 0-2-2h-2 M6 21V5a2 2 0 0 1 2-2h8a2 2 0 0 1 2 2v16",
        "mail": "M22 7l-8.991 5.727a2 2 0 0 1-2.009 0L2 7 M4 4h16a2 2 0 0 1 2 2v12a2 2 0 0 1 -2 2h-16a2 2 0 0 1 -2 -2v-12a2 2 0 0 1 2 -2Z",
        "calendar": "M8 2v3 M16 2v3 M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z M3 9h18",
        "code": "M18 16l 4-4-4-4 M6 8l-4 4 4 4 M14.5 4l-5 16",
        "terminal": "M7 11l 2-2-2-2 M11 13h4 M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z",
        "database": "M3 5a9 3 0 1 0 18 0a9 3 0 1 0 -18 0Z M3 5V19A9 3 0 0 0 21 19V5 M3 12A9 3 0 0 0 21 12",
        "chip": "M12 20v2 M12 2v2 M17 20v2 M17 2v2 M2 12h2 M2 17h2 M2 7h2 M20 12h2 M20 17h2 M20 7h2 M7 20v2 M7 2v2 M6 4h12a2 2 0 0 1 2 2v12a2 2 0 0 1 -2 2h-12a2 2 0 0 1 -2 -2v-12a2 2 0 0 1 2 -2Z M9 8h6a1 1 0 0 1 1 1v6a1 1 0 0 1 -1 1h-6a1 1 0 0 1 -1 -1v-6a1 1 0 0 1 1 -1Z",
        "bug": "M12 20v-9 M14 7a4 4 0 0 1 4 4v3a6 6 0 0 1-12 0v-3a4 4 0 0 1 4-4z M14.12 3.88 16 2 M21 21a4 4 0 0 0-3.81-4 M21 5a4 4 0 0 1-3.55 3.97 M22 13h-4 M3 21a4 4 0 0 1 3.81-4 M3 5a4 4 0 0 0 3.55 3.97 M6 13H2 M8 2l 1.88 1.88 M9 7.13V6a3 3 0 1 1 6 0v1.13",
        "robot": "M12 8V4H8 M6 8h12a2 2 0 0 1 2 2v8a2 2 0 0 1 -2 2h-12a2 2 0 0 1 -2 -2v-8a2 2 0 0 1 2 -2Z M2 14h2 M20 14h2 M15 13v2 M9 13v2",
        "cloud": "M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9Z",
        "globe": "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0Z M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20 M2 12h20",
        "book": "M4 19.5v-15A2.5 2.5 0 0 1 6.5 2H19a1 1 0 0 1 1 1v18a1 1 0 0 1-1 1H6.5a1 1 0 0 1 0-5H20",
        "school": "M21.42 10.922a1 1 0 0 0-.019-1.838L12.83 5.18a2 2 0 0 0-1.66 0L2.6 9.08a1 1 0 0 0 0 1.832l8.57 3.908a2 2 0 0 0 1.66 0z M22 10v6 M6 12.5V16a6 3 0 0 0 12 0v-3.5",
        "pen": "M13 21h8 M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-.5.83l-1.321 4.352a.5.5 0 0 0 .623.622l4.353-1.32a2 2 0 0 0 .83-.497z",
        "lightbulb": "M15 14c.2-1 .7-1.7 1.5-2.5 1-.9 1.5-2.2 1.5-3.5A6 6 0 0 0 6 8c0 1 .2 2.2 1.5 3.5.7.7 1.3 1.5 1.5 2.5 M9 18h6 M10 22h4",
        "brain": "M12 18V5 M15 13a4.17 4.17 0 0 1-3-4 4.17 4.17 0 0 1-3 4 M17.598 6.5A3 3 0 1 0 12 5a3 3 0 1 0-5.598 1.5 M17.997 5.125a4 4 0 0 1 2.526 5.77 M18 18a4 4 0 0 0 2-7.464 M19.967 17.483A4 4 0 1 1 12 18a4 4 0 1 1-7.967-.517 M6 18a4 4 0 0 1-2-7.464 M6.003 5.125a4 4 0 0 0-2.526 5.77",
        "flask": "M14 2v6a2 2 0 0 0 .245.96l5.51 10.08A2 2 0 0 1 18 22H6a2 2 0 0 1-1.755-2.96l5.51-10.08A2 2 0 0 0 10 8V2 M6.453 15h11.094 M8.5 2h7",
        "puzzle": "M15.39 4.39a1 1 0 0 0 1.68-.474 2.5 2.5 0 1 1 3.014 3.015 1 1 0 0 0-.474 1.68l1.683 1.682a2.414 2.414 0 0 1 0 3.414L19.61 15.39a1 1 0 0 1-1.68-.474 2.5 2.5 0 1 0-3.014 3.015 1 1 0 0 1 .474 1.68l-1.683 1.682a2.414 2.414 0 0 1-3.414 0L8.61 19.61a1 1 0 0 0-1.68.474 2.5 2.5 0 1 1-3.014-3.015 1 1 0 0 0 .474-1.68l-1.683-1.682a2.414 2.414 0 0 1 0-3.414L4.39 8.61a1 1 0 0 1 1.68.474 2.5 2.5 0 1 0 3.014-3.015 1 1 0 0 1-.474-1.68l1.683-1.682a2.414 2.414 0 0 1 3.414 0z",
        "target": "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0Z M6 12a6 6 0 1 0 12 0a6 6 0 1 0 -12 0Z M10 12a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z",
        "palette": "M12 22a1 1 0 0 1 0-20 10 9 0 0 1 10 9 5 5 0 0 1-5 5h-2.25a1.75 1.75 0 0 0-1.4 2.8l.3.4a1.75 1.75 0 0 1-1.4 2.8z M13 6.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z M17 10.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z M6 12.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z M8 7.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z",
        "image": "M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z M7 9a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M21 15l-3.086-3.086a2 2 0 0 0-2.828 0L6 21",
        "camera": "M13.997 4a2 2 0 0 1 1.76 1.05l.486.9A2 2 0 0 0 18.003 7H20a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V9a2 2 0 0 1 2-2h1.997a2 2 0 0 0 1.759-1.048l.489-.904A2 2 0 0 1 10.004 4z M9 13a3 3 0 1 0 6 0a3 3 0 1 0 -6 0Z",
        "film": "M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z M7 3v18 M3 7.5h4 M3 12h18 M3 16.5h4 M17 3v18 M17 7.5h4 M17 16.5h4",
        "music": "M9 18V5l12-2v13 M3 18a3 3 0 1 0 6 0a3 3 0 1 0 -6 0Z M15 16a3 3 0 1 0 6 0a3 3 0 1 0 -6 0Z",
        "headphones": "M3 14h3a2 2 0 0 1 2 2v3a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-7a9 9 0 0 1 18 0v7a2 2 0 0 1-2 2h-1a2 2 0 0 1-2-2v-3a2 2 0 0 1 2-2h3",
        "gamepad": "M6 11L10 11 M8 9L8 13 M15 12L15.01 12 M18 10L18.01 10 M17.32 5H6.68a4 4 0 0 0-3.978 3.59c-.006.052-.01.101-.017.152C2.604 9.416 2 14.456 2 16a3 3 0 0 0 3 3c1 0 1.5-.5 2-1l1.414-1.414A2 2 0 0 1 9.828 16h4.344a2 2 0 0 1 1.414.586L17 18c.5.5 1 1 2 1a3 3 0 0 0 3-3c0-1.545-.604-6.584-.685-7.258-.007-.05-.011-.1-.017-.151A4 4 0 0 0 17.32 5z",
        "phone": "M7 2h10a2 2 0 0 1 2 2v16a2 2 0 0 1 -2 2h-10a2 2 0 0 1 -2 -2v-16a2 2 0 0 1 2 -2Z M12 18h.01",
        "chat": "M2.992 16.342a2 2 0 0 1 .094 1.167l-1.065 3.29a1 1 0 0 0 1.236 1.168l3.413-.998a2 2 0 0 1 1.099.092 10 10 0 1 0-4.777-4.719",
        "people": "M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2 M16 3.128a4 4 0 0 1 0 7.744 M22 21v-2a4 4 0 0 0-3-3.87 M5 7a4 4 0 1 0 8 0a4 4 0 1 0 -8 0Z",
        "bell": "M10.268 21a2 2 0 0 0 3.464 0 M3.262 15.326A1 1 0 0 0 4 17h16a1 1 0 0 0 .74-1.673C19.41 13.956 18 12.499 18 8A6 6 0 0 0 6 8c0 4.499-1.411 5.956-2.738 7.326",
        "lock": "M5 11h14a2 2 0 0 1 2 2v7a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-7a2 2 0 0 1 2 -2Z M7 11V7a5 5 0 0 1 10 0v4",
        "key": "M2.586 17.414A2 2 0 0 0 2 18.828V21a1 1 0 0 0 1 1h3a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h1a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h.172a2 2 0 0 0 1.414-.586l.814-.814a6.5 6.5 0 1 0-4-4z M16 7.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z",
        "shield": "M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z",
        "wrench": "M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.106-3.105c.32-.322.863-.22.983.218a6 6 0 0 1-8.259 7.057l-7.91 7.91a1 1 0 0 1-2.999-3l7.91-7.91a6 6 0 0 1 7.057-8.259c.438.12.54.662.219.984z",
        "flag": "M4 22V4a1 1 0 0 1 .4-.8A6 6 0 0 1 8 2c3 0 5 2 7.333 2q2 0 3.067-.8A1 1 0 0 1 20 4v10a1 1 0 0 1-.4.8A6 6 0 0 1 16 16c-3 0-5-2-8-2a6 6 0 0 0-4 1.528",
        "home": "M15 21v-8a1 1 0 0 0-1-1h-4a1 1 0 0 0-1 1v8 M3 10a2 2 0 0 1 .709-1.528l7-6a2 2 0 0 1 2.582 0l7 6A2 2 0 0 1 21 10v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z",
        "cart": "M2.05 2.05l 1.099-.028a1 1 0 0 1 1.008.815l2.69 14.347A1 1 0 0 0 7.83 18H18 M4.563 5h16.435a1 1 0 0 1 .981 1.204l-1.026 6.226A2 2 0 0 1 18.962 14H6.25 M16 20a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M6 20a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z",
        "gift": "M12 7v14 M20 11v8a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-8 M7.5 7a1 1 0 0 1 0-5A4.8 8 0 0 1 12 7a4.8 8 0 0 1 4.5-5 1 1 0 0 1 0 5 M4 7h16a1 1 0 0 1 1 1v2a1 1 0 0 1 -1 1h-16a1 1 0 0 1 -1 -1v-2a1 1 0 0 1 1 -1Z",
        "coffee": "M10 2v2 M14 2v2 M16 8a1 1 0 0 1 1 1v8a4 4 0 0 1-4 4H7a4 4 0 0 1-4-4V9a1 1 0 0 1 1-1h14a4 4 0 1 1 0 8h-1 M6 2v2",
        "food": "M3 2v7c0 1.1.9 2 2 2h4a2 2 0 0 0 2-2V2 M7 2v20 M21 15V2a5 5 0 0 0-5 5v6c0 1.1.9 2 2 2h3Zm0 0v7",
        "heart": "M2 9.5a5.5 5.5 0 0 1 9.591-3.676.56.56 0 0 0 .818 0A5.49 5.49 0 0 1 22 9.5c0 2.29-1.5 4-3 5.5l-5.492 5.313a2 2 0 0 1-3 .019L5 15c-1.5-1.5-3-3.2-3-5.5",
        "star": "M11.525 2.295a.53.53 0 0 1 .95 0l2.31 4.679a2.123 2.123 0 0 0 1.595 1.16l5.166.756a.53.53 0 0 1 .294.904l-3.736 3.638a2.123 2.123 0 0 0-.611 1.878l.882 5.14a.53.53 0 0 1-.771.56l-4.618-2.428a2.122 2.122 0 0 0-1.973 0L6.396 21.01a.53.53 0 0 1-.77-.56l.881-5.139a2.122 2.122 0 0 0-.611-1.879L2.16 9.795a.53.53 0 0 1 .294-.906l5.165-.755a2.122 2.122 0 0 0 1.597-1.16z",
        "trophy": "M10 14.66V17a1 1 0 0 1-1 1 2 2 0 0 0-2 2v2 M14 14.66V17a1 1 0 0 0 1 1 2 2 0 0 1 2 2v2 M17.916 10H19.5A2.5 2.5 0 0 0 22 7.5V5a1 1 0 0 0-1-1h-3 M4 22h16 M6 9a6 6 0 0 0 12 0V3a1 1 0 0 0-1-1H7a1 1 0 0 0-1 1z M6.084 10H4.5A2.5 2.5 0 0 1 2 7.5V5a1 1 0 0 1 1-1h3",
        "rocket": "M12 15v5s3.03-.55 4-2c1.08-1.62 0-5 0-5 M4.5 16.5c-1.5 1.26-2 5-2 5s3.74-.5 5-2c.71-.84.7-2.13-.09-2.91a2.18 2.18 0 0 0-2.91-.09 M9 12a22 22 0 0 1 2-3.95A12.88 12.88 0 0 1 22 2c0 2.72-.78 7.5-6 11a22.4 22.4 0 0 1-4 2z M9 12H4s.55-3.03 2-4c1.62-1.08 5 .05 5 .05",
        "plane": "M17.8 19.2 16 11l3.5-3.5C21 6 21.5 4 21 3c-1-.5-3 0-4.5 1.5L13 8 4.8 6.2c-.5-.1-.9.1-1.1.5l-.3.5c-.2.5-.1 1 .3 1.3L9 12l-2 3H4l-1 1 3 2 2 3 1-1v-3l3-2 3.5 5.3c.3.4.8.5 1.3.3l.5-.2c.4-.3.6-.7.5-1.2z",
        "map": "M14.106 5.553a2 2 0 0 0 1.788 0l3.659-1.83A1 1 0 0 1 21 4.619v12.764a1 1 0 0 1-.553.894l-4.553 2.277a2 2 0 0 1-1.788 0l-4.212-2.106a2 2 0 0 0-1.788 0l-3.659 1.83A1 1 0 0 1 3 19.381V6.618a1 1 0 0 1 .553-.894l4.553-2.277a2 2 0 0 1 1.788 0z M15 5.764v15 M9 3.236v15",
        "mountain": "M8 3l 4 8 5-5 5 15H2L8 3z",
        "leaf": "M11 20a10 10 0 0010-10 25.9 25.9 0 00-1.04-7.281 1 1 0 00-1.755-.325C15.833 5.5 13 5.5 9.8 6.1A7 7 0 0011 20 M2 21a5 5 0 012.911-4.544C7.613 15.212 8.351 15.24 11 13",
        "bolt": "M15.914 4a1.5 1.5 0 00-2.474-1.561l-9 9A1.5 1.5 0 005.5 14h4.002a.5.5 0 01.471.666L8.086 20a1.5 1.5 0 002.475 1.56l9-9A1.5 1.5 0 0018.5 10h-3.997a.5.5 0 01-.472-.667z",
        "anchor": "M12 6v16 M19 13l 2-1a9 9 0 0 1-18 0l2 1 M9 11h6 M10 4a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z",
        "paw": "M9 4a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M16 8a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M18 16a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M9 10a5 5 0 0 1 5 5v3.5a3.5 3.5 0 0 1-6.84 1.045Q6.52 17.48 4.46 16.84A3.5 3.5 0 0 1 5.5 10Z",
    ]
}

/// Projects' own icons, fetched once and kept. A fetch that fails on the
/// way (a dropped link, a Mac that is busy) is tried again; only "this
/// project has no icon" is remembered.
@MainActor
@Observable
final class ProjectIcons {
    private(set) var images: [String: UIImage] = [:]
    /// The picture each image came from, and what was asked for already.
    @ObservationIgnored private var stamps: [String: String] = [:]
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private let directory: URL
    /// The first wait after a failed fetch; it doubles for each of the few
    /// tries that follow.
    @ObservationIgnored var retryAfter: Duration = .seconds(1)
    @ObservationIgnored var tries = 5

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("project-icons", isDirectory: true)) {
        self.directory = directory
    }

    /// The icon if it is here; otherwise it is fetched, and showing it later
    /// is up to whoever follows `images`.
    func image(_ project: Project, from client: DiriClient?) -> UIImage? {
        guard let stamp = project.icon else { return nil }
        let key = "\(project.gateway ?? "") \(project.id)"
        // No client yet is no answer: ask once there is one.
        if stamps[key] != stamp, let client, asked.insert("\(key) \(stamp)").inserted {
            Task { await load(project.id, key: key, stamp: stamp, client) }
        }
        return images[key]
    }

    private func load(_ project: String, key: String, stamp: String, _ client: DiriClient) async {
        let name = (key + stamp).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let file = directory.appendingPathComponent(String(name.suffix(200)))
        // "0" is a project the Mac has not looked into yet.
        var data = stamp == "0" ? nil : try? Data(contentsOf: file)
        var wait = retryAfter
        for attempt in 1 ... max(tries, 1) where data == nil {
            do {
                data = try await client.projectIcon(project)
            } catch let DiriClient.Failure.http(code, _) where (400 ..< 500).contains(code) {
                return // It has none, or it is not this Mac's: asking again changes nothing.
            } catch {
                guard attempt < tries, !Task.isCancelled else { break }
                try? await Task.sleep(for: wait)
                wait = wait * 2
                continue
            }
            if let data, stamp != "0" {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
            }
        }
        guard let data else {
            // Still nothing: the next look at the project asks again.
            asked.remove("\(key) \(stamp)")
            return
        }
        guard let image = UIImage(data: data) else { return }
        stamps[key] = stamp
        images[key] = image
    }
}

/// A project's tile: the look picked for it, its own icon, or its first letter.
final class TileView: UIView {
    private let letter = UILabel(), picture = UIImageView()
    private var look = ProjectLook.letter

    override init(frame: CGRect) {
        super.init(frame: frame)
        letter.textAlignment = .center
        layer.cornerCurve = .continuous
        clipsToBounds = true
        for view in [letter, picture] as [UIView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(_ name: String, _ look: ProjectLook) {
        self.look = look
        letter.text = name.first.map { String($0).uppercased() }
        setNeedsLayout()
    }

    /// The edge's colour is worked out in layout.
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height * 0.28
        letter.font = Odin.font(8.5, .semibold)
        letter.frame = bounds
        letter.isHidden = false
        picture.isHidden = false
        picture.frame = bounds
        picture.contentMode = .center
        layer.borderWidth = 0
        switch look {
        case .letter:
            backgroundColor = Odin.Ink.tile
            letter.textColor = Odin.Ink.secondary
            picture.isHidden = true
        case let .picture(image):
            backgroundColor = .clear
            letter.isHidden = true
            picture.contentMode = .scaleAspectFill
            picture.image = image
            layer.borderWidth = 0.5
            layer.borderColor = Odin.Ink.text.withAlphaComponent(0.09).resolvedColor(with: traitCollection).cgColor
        case let .style(glyph, color):
            backgroundColor = color ?? .clear
            letter.textColor = .white
            letter.isHidden = glyph != nil
            picture.isHidden = glyph == nil
            picture.image = glyph.flatMap { ProjectStyles.glyph($0, side: bounds.height * (color == nil ? 0.93 : 0.8)) }
            picture.tintColor = color == nil ? Odin.Ink.secondary : .white
        }
    }

    /// The same tile for a system menu, which only takes images.
    static func image(_ name: String, _ look: ProjectLook, side: CGFloat = 20, traits: UITraitCollection = .current) -> UIImage {
        let box = CGRect(x: 0, y: 0, width: side, height: side)
        var template = false
        let image = UIGraphicsImageRenderer(size: box.size).image { _ in
            let shape = UIBezierPath(roundedRect: box, cornerRadius: side * 0.28)
            func draw(letterIn color: UIColor) {
                let text = NSAttributedString(string: name.first.map { String($0).uppercased() } ?? "", attributes: [
                    .font: UIFont.systemFont(ofSize: side * 0.6, weight: .semibold), .foregroundColor: color,
                ])
                let size = text.size()
                text.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2))
            }
            @MainActor func draw(glyph: String, _ share: CGFloat, _ color: UIColor) {
                let inner = side * share
                ProjectStyles.glyph(glyph, side: inner)?.withTintColor(color).draw(in: box.insetBy(dx: (side - inner) / 2, dy: (side - inner) / 2))
            }
            switch look {
            case .letter:
                template = true
                UIColor.black.withAlphaComponent(0.16).setFill()
                shape.fill()
                draw(letterIn: .black)
            case let .picture(picture):
                shape.addClip()
                picture.draw(in: box)
            case let .style(glyph, color):
                if let color {
                    color.resolvedColor(with: traits).setFill()
                    shape.fill()
                }
                template = color == nil
                if let glyph { draw(glyph: glyph, color == nil ? 0.93 : 0.8, color == nil ? .black : .white) } else { draw(letterIn: .white) }
            }
        }
        return image.withRenderingMode(template ? .alwaysTemplate : .alwaysOriginal)
    }
}
