import Foundation

/// A model as the Mac's own picker writes it: what sets it apart, then its
/// version ("Opus 5.5", "Neon 4"). The logo beside it already says whose it is.
/// Transcribed from `mln_name` in `diri-odin/src/model_line.odin`, whose test
/// table `ModelTitleTests` repeats.
struct ModelTitle: Equatable, Sendable {
    var name: String
    var version = ""

    /// Both, for a place that says them in one colour.
    var text: String { version.isEmpty ? name : "\(name) \(version)" }

    init(name: String, version: String = "") {
        self.name = name
        self.version = version
    }

    /// `provider` is the Mac's id for the agent, or the session's kind.
    init(_ label: String, id: String, provider: String) {
        self.init(name: label)
        let suffix = " (default)"
        if label.hasSuffix(suffix) {
            self.init(name: String(label.dropLast(suffix.count)), version: "default")
            return
        }
        let brand: String
        switch provider {
        case "claude", "claude-code": brand = "Claude"
        case "codex", "openai": brand = "GPT"
        case "gemini": brand = "Gemini"
        default: return
        }
        var rest = Substring(label)
        if label.hasPrefix(brand), let next = label.dropFirst(brand.count).first, next == " " || next == "-" {
            rest = label.dropFirst(brand.count + 1)
        } else if brand != "Claude" {
            return // not one of the maker's own names
        }
        var note = "" // "Hydrogen (High)": said after the version
        if rest.hasSuffix(")"), let open = rest.range(of: " (", options: .backwards), open.lowerBound > rest.startIndex {
            note = String(rest[open.lowerBound...])
            rest = rest[..<open.lowerBound]
        }
        var kept: [Substring] = [], version = ""
        for word in rest.split(whereSeparator: { $0 == " " || $0 == "-" }) {
            guard Self.isVersion(word) else { kept.append(word); continue }
            guard version.isEmpty else { return }
            version = String(word)
        }
        guard !kept.isEmpty else { return } // "GPT-5.4": the number is the name
        if version.isEmpty { version = Self.version(inID: id) }
        self.init(name: kept.joined(separator: " "), version: version.isEmpty ? String(note.dropFirst()) : version + note)
    }

    private static func isVersion(_ word: Substring) -> Bool {
        guard word.count <= 5, let first = word.first, ("0" ... "9").contains(first) else { return false }
        return word.allSatisfy { $0 == "." || ("0" ... "9").contains($0) }
    }

    /// Some agents leave the version out of the name: "claude-opus-5-5" is
    /// 5.5 and "gemini-4-neon-high" is 4. A date isn't a version.
    private static func version(inID id: String) -> String {
        var found: [Substring] = []
        for word in id.split(separator: "-") {
            if isVersion(word), word.count <= 4 { found.append(word) } else if !found.isEmpty { break }
        }
        return found.joined(separator: ".")
    }
}
