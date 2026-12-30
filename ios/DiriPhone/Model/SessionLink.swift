import Foundation

/// `diri://session/<id>`: opens one session, from a widget or voice mode on the
/// Lock Screen.
enum SessionLink {
    static func id(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "diri", url.host?.lowercased() == "session" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 1, let id = parts.first, isSessionID(id) else { return nil }
        return id
    }

    /// The shape of a session id from the Mac (remote terminals look like `r:0123456789ab`);
    /// anything else is not opened.
    static func isSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ":") }
    }
}

/// The other links the widgets and the Lock Screen open.
enum OutsideLink: Equatable {
    /// `diri://usage`: today's usage.
    case usage
    /// `diri://voice/<id>`: voice mode was paused on the Lock Screen; go on.
    case voice(String)

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "diri" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        switch url.host?.lowercased() {
        case "usage" where parts.isEmpty: self = .usage
        case "voice":
            guard parts.count == 1, SessionLink.isSessionID(parts[0]) else { return nil }
            self = .voice(parts[0])
        default: return nil
        }
    }

    static func session(_ id: String) -> URL? { link("session", id) }
    static func voice(_ id: String) -> URL? { link("voice", id) }
    static let usageURL = URL(string: "diri://usage")!

    private static func link(_ host: String, _ id: String) -> URL? {
        SessionLink.isSessionID(id) ? URL(string: "diri://\(host)/\(id)") : nil
    }
}
