import Foundation

/// The chats and folders last seen on the paired Macs, so a share can be
/// addressed while none of them answers. Titles and paths only: how to reach
/// a Mac stays in the keychain.
struct ShareCatalog: Codable, Equatable, Sendable {
    struct Chat: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var project: String
        var kind: String
        /// The agent waits for an answer, and a message would be taken as it.
        var isAsking: Bool
        var usedAt: Double
    }

    struct Folder: Codable, Equatable, Sendable {
        var path: String
        var name: String
    }

    struct Mac: Codable, Equatable, Identifiable, Sendable {
        /// The paired gateway's id.
        var id: String
        var name: String
        var chats: [Chat]
        var folders: [Folder]
        var features: [String]

        var takesFiles: Bool { features.contains("uploadFiles") }
        var takesPictures: Bool { features.contains("upload") }
        /// It delivers each message id once. Without that a share could
        /// arrive twice, so it isn't offered.
        var takesShares: Bool { features.contains("sendOnce") && features.contains("models") }
    }

    /// How the last new chat was started, as the New page keeps it.
    struct Start: Codable, Equatable, Sendable {
        var model: String?
        var effort: String?
        var permission: String?
    }

    /// Where the last share went.
    struct Target: Codable, Equatable, Hashable, Sendable {
        var gateway: String
        var chat: String?
        var folder: String?
    }

    static let schemaVersion = 1

    var schemaVersion = ShareCatalog.schemaVersion
    var macs: [Mac] = []
    var start = Start()
    var last: Target?

    static func url(in box: ShareBox) -> URL { box.root.deletingLastPathComponent().appendingPathComponent("catalog.json") }

    /// A list this build can't read is made again, so it is not kept.
    static func load(_ box: ShareBox?) -> ShareCatalog {
        guard let box, let data = try? Data(contentsOf: url(in: box)), (try? Stored.version(of: data)) == schemaVersion,
              let catalog = try? Stored.decode(ShareCatalog.self, from: data) else { return ShareCatalog() }
        return catalog
    }

    func save(_ box: ShareBox?) {
        guard let box, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: Self.url(in: box), options: ShareBox.options)
    }

    /// Only the Macs still paired, in their order.
    func keeping(_ gateways: [String]) -> ShareCatalog {
        var copy = self
        copy.macs = gateways.compactMap { id in macs.first { $0.id == id } }
        if let last, !gateways.contains(last.gateway) { copy.last = nil }
        return copy
    }

    mutating func put(_ mac: Mac) {
        if let index = macs.firstIndex(where: { $0.id == mac.id }) { macs[index] = mac } else { macs.append(mac) }
    }

    static let mostChats = 200
}

extension ShareCatalog.Mac {
    /// What a share can go to on this Mac, the newest first.
    init(id: String, name: String, sessions: [SessionRecord], projects: [Project], features: Set<String>) {
        let names = Dictionary(projects.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        let newest = sessions.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
        chats = newest.filter { $0.isOdinChat && !$0.isArchived && $0.settled != true }.prefix(ShareCatalog.mostChats).map { session in
            let folder = (session.cwd as NSString).lastPathComponent, title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return ShareCatalog.Chat(id: session.id, title: title.isEmpty ? folder : title, project: names[session.projectID] ?? folder,
                                     kind: session.effectiveKind.id, isAsking: session.approval != nil || session.ask != nil, usedAt: session.updatedAt)
        }
        // Projects in the order they were last worked in, as the New page has them.
        var seen: Set<String> = []
        let used = newest.compactMap { session in projects.first { $0.id == session.projectID }?.root }
        folders = (used + projects.compactMap(\.root)).filter { !$0.isEmpty && seen.insert($0).inserted }.map { path in
            ShareCatalog.Folder(path: path, name: projects.first { $0.root == path }?.displayName ?? (path as NSString).lastPathComponent)
        }
        self.id = id
        self.name = name
        self.features = features.sorted()
    }
}
