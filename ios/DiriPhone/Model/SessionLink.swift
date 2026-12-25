import Foundation

/// `diri://session/<id>`: opens one session, so a notification sent from the
/// Mac (an agent blocked on a permission prompt) lands where it can be answered.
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
