import Foundation

/// Something shared into Diri, on this iPhone until a chat has it.
struct ShareItem: Codable, Equatable, Identifiable, Sendable {
    struct File: Codable, Equatable, Sendable {
        /// Its name in the item's folder.
        var stored: String
        /// The name it was shared under.
        var name: String
        var isPicture: Bool
        /// What the Mac calls it, once it is there.
        var upload: String?
    }

    /// A chat that doesn't exist yet.
    struct Start: Codable, Equatable, Sendable {
        var folder: String
        var model: String?
        var effort: String?
        var permission: String?
    }

    static let schemaVersion = 1

    var schemaVersion = ShareItem.schemaVersion
    /// Also the message's id. The Mac takes each id once, so whoever sends
    /// this, and however often, it arrives as one message.
    var id = UUID().uuidString
    /// The folder it is in. Stays when `id` changes.
    var key: String
    var gateway: String
    /// The chat it is for, or nil with a `start`.
    var chat: String?
    var start: Start?
    /// Left in the message field rather than sent.
    var isDraft: Bool
    var text: String
    var files: [File] = []
    /// Why it is a draft, when someone had wanted it sent.
    var problem: String?
}

/// Where the share sheet leaves what it was given and the app picks it up: a
/// folder per item in the App Group. Nothing secret goes in here.
struct ShareBox: Sendable {
    static let appGroup = "group.dev.dirijor.ios"

    /// What the Mac takes in one upload (`PHONE_UPLOAD_MAX`).
    static let largestFile = 12 << 20

    let root: URL

    init(root: URL) { self.root = root }

    /// Nil in a build without the App Group.
    static var shared: ShareBox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            .map { ShareBox(root: $0.appendingPathComponent("share", isDirectory: true)) }
    }

    func folder(_ key: String) -> URL { root.appendingPathComponent(key, isDirectory: true) }
    func url(_ file: ShareItem.File, in key: String) -> URL { folder(key).appendingPathComponent(file.stored) }

    // MARK: Being put together

    private static let unfinished = "new-"

    /// A folder for files while the sheet is still open. It becomes an item in
    /// one rename, so a sheet iOS ends halfway leaves nothing half made.
    func begin(now: Date = .now) throws -> String {
        let key = "\(Self.unfinished)\(Int(now.timeIntervalSince1970))-\(UUID().uuidString)"
        try make(folder(key))
        return key
    }

    /// Makes it an item; from here on it is kept until the Mac has it.
    func commit(_ item: ShareItem) throws -> ShareItem {
        guard item.key.hasPrefix(Self.unfinished) else {
            try write(item)
            return item
        }
        let draft = item.key
        var item = item
        item.key = UUID().uuidString
        try JSONEncoder().encode(item).write(to: folder(draft).appendingPathComponent("item.json"), options: Self.options)
        try FileManager.default.moveItem(at: folder(draft), to: folder(item.key))
        return item
    }

    /// Sheets that never finished, once they can't still be open.
    func sweep(now: Date = .now) {
        for name in names() where name.hasPrefix(Self.unfinished) {
            let began = name.dropFirst(Self.unfinished.count).prefix { $0 != "-" }
            if now.timeIntervalSince1970 - (Double(began) ?? 0) > 24 * 3600 { remove(name) }
        }
    }

    // MARK: Items

    func items() -> [ShareItem] {
        names().filter { !$0.hasPrefix(Self.unfinished) }.sorted().compactMap { name in
            guard let data = try? Data(contentsOf: folder(name).appendingPathComponent("item.json")) else { return nil }
            do {
                let version = try Stored.version(of: data)
                guard version == ShareItem.schemaVersion else { throw Stored.Problem.newer(version) }
                var item = try Stored.decode(ShareItem.self, from: data)
                item.key = name
                return item
            } catch {
                // Kept where it is, for a build that can.
                Stored.log.error("something shared could not be read: \((error as? Stored.Problem).map { "\($0)" } ?? "no access", privacy: .public)")
                return nil
            }
        }
    }

    /// Fails for an item that was removed meanwhile: it was sent, and writing
    /// it again would bring it back.
    func write(_ item: ShareItem) throws {
        try JSONEncoder().encode(item).write(to: folder(item.key).appendingPathComponent("item.json"), options: Self.options)
    }

    func remove(_ key: String) { try? FileManager.default.removeItem(at: folder(key)) }

    // MARK: Files

    /// Readable behind the lock screen, as sending can go on there.
    static let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    private func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] }

    private func make(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        // On another iPhone these would be sent a second time.
        var values = URLResourceValues(), root = root
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }
}
