import SwiftUI
import UIKit

/// One of the Mac's spaces: some projects of the sidebar under a name
/// (`spaces.odin`). A Mac without any has none here, and the phone then shows
/// what it always did.
struct Space: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    /// One of `ProjectStyles.colors`, and of its glyphs. No icon is the first letter.
    var color: String
    var icon: String?
    /// The theme or skin of its own, "" or nil for the app's.
    var look: String?
    /// That look's colours. One alone is always that, whatever the phone's appearance.
    var light: Palette?
    var dark: Palette?
    var projects: [String]

    static let diri = Space(id: "00000000", name: "Diri", color: "gray", icon: "diri", projects: [])

    var colors: SpaceColors? { SpaceColors(light: light, dark: dark) }
}

/// Something a space can look like.
struct SpaceLook: Decodable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var skin: Bool
    var light: Palette?
    var dark: Palette?

    var colors: SpaceColors? { SpaceColors(light: light, dark: dark) }
}

/// A look's colours under the phone's own names (`Phone_Ink` in `phone_spaces.odin`).
struct Palette: Codable, Equatable, Sendable {
    enum Ink: String, CaseIterable, Sendable {
        case side, page, card, raised, field, border, borderStrong = "border_strong", hover, active, tile
        case text, secondary, muted, primary, onPrimary = "on_primary", running, waiting, asks, failed
        case keyword, string = "str", number, type, function, link
    }

    private let colors: [Ink: UIColor]

    init(_ hex: [Ink: UInt32]) {
        colors = hex.mapValues { hex in
            func part(_ shift: UInt32) -> CGFloat { CGFloat(hex >> shift & 0xFF) / 255 }
            return UIColor(red: part(24), green: part(16), blue: part(8), alpha: part(0))
        }
    }

    subscript(_ ink: Ink) -> UIColor? { colors[ink] }

    /// "RRGGBBAA" under each name. One this build does not know is left out.
    init(from decoder: Decoder) throws {
        let words = try decoder.singleValueContainer().decode([String: String].self)
        self.init(words.reduce(into: [:]) { found, word in
            if let ink = Ink(rawValue: word.key), word.value.count == 8, let hex = UInt32(word.value, radix: 16) { found[ink] = hex }
        })
    }

    func encode(to encoder: Encoder) throws {
        var words: [String: String] = [:]
        for (ink, color) in colors {
            var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            words[ink.rawValue] = [r, g, b, a].map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
        }
        var container = encoder.singleValueContainer()
        try container.encode(words)
    }
}

/// What a window, or a part of it, wears instead of the phone's own colours.
struct SpaceColors: Equatable, Sendable {
    let light: Palette?
    let dark: Palette?

    init?(light: Palette?, dark: Palette?) {
        guard light != nil || dark != nil else { return nil }
        (self.light, self.dark) = (light, dark)
    }

    /// A look with one of the two is that at any time of day.
    var style: UIUserInterfaceStyle { light == nil ? .dark : dark == nil ? .light : .unspecified }
}

/// Carries a look down the views. Every colour of `Odin.Ink` reads it, so what
/// is on screen changes where it stands.
struct SpaceColorsTrait: UITraitDefinition {
    static let defaultValue: SpaceColors? = nil
    static let affectsColorAppearance = true
    static let name = "SpaceColors"
}

private struct SpaceColorsKey: EnvironmentKey {
    static let defaultValue: SpaceColors? = nil
}

extension SpaceColorsKey: UITraitBridgedEnvironmentKey {
    static func read(from traits: UITraitCollection) -> SpaceColors? { traits[SpaceColorsTrait.self] }
    static func write(to traits: inout UIMutableTraits, value: SpaceColors?) { traits[SpaceColorsTrait.self] = value }
}

extension EnvironmentValues {
    /// The look a SwiftUI page is drawn in.
    var spaceColors: SpaceColors? {
        get { self[SpaceColorsKey.self] }
        set { self[SpaceColorsKey.self] = newValue }
    }
}

extension Palette.Ink {
    /// The phone's own colours, or those of the look worn where this is drawn.
    func color(_ light: UIColor, _ dark: UIColor) -> UIColor {
        UIColor { traits in
            let night = traits.userInterfaceStyle == .dark
            let look = traits[SpaceColorsTrait.self]
            return (night ? look?.dark : look?.light)?[self] ?? (night ? dark : light)
        }
    }
}

/// Which space each session is in.
struct SpaceHomes: Equatable {
    /// The place of each project's space. One that is in none is in the first.
    private var places: [String: Int] = [:]
    private var spacePlaces: [String: Int] = [:]
    var open: Int

    init(_ spaces: [Space], open: Int) {
        for (place, space) in spaces.enumerated() {
            spacePlaces[space.id] = place
            for project in space.projects { places[project] = place }
        }
        self.open = open
    }

    func place(of project: String) -> Int { places[project] ?? 0 }

    func place(of session: SessionRecord) -> Int {
        if let id = session.spaceID, let place = spacePlaces[id] { return place }
        return place(of: session.projectID)
    }

    /// A session another one started is where that one is, whatever its folder.
    func places(of sessions: [SessionRecord]) -> [Int] {
        guard sessions.contains(where: { $0.parentID ?? $0.parent != nil }) else { return sessions.map { place(of: $0) } }
        let byID = Dictionary(sessions.indices.map { (sessions[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        return sessions.map { session in place(of: Self.top(of: session) { byID[$0].map { sessions[$0] } }) }
    }

    static func top(of session: SessionRecord, find: (String) -> SessionRecord?) -> SessionRecord {
        var top = session, seen: Set<String> = [session.id]
        while let id = top.parentID ?? top.parent {
            guard let above = find(id) else { return top }
            guard seen.insert(id).inserted else { return session } // a loop has no top
            top = above
        }
        return top
    }
}
