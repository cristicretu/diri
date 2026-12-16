import Foundation

/// `diri://session/<id>`: opens one session, so a notification sent from the
/// Mac (an agent blocked on a permission prompt) lands where it can be answered.
enum SessionLink {
    static func id(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "diri", url.host?.lowercased() == "session" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 1, let id = parts.first,
              !id.isEmpty, id.count <= 128,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        return id
    }
}
