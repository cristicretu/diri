import Foundation
import Observation

extension DiriClient {
    /// Everything a space can look like, with its colours.
    func spaceLooks() async throws -> [SpaceLook] {
        struct Payload: Decodable { var looks: [Lossy<SpaceLook>] }
        return try decode(Payload.self, from: try await send(try request("/api/spaces"))).looks.compactMap(\.value)
    }

    /// Asks the Mac for a change. The answer is the id of the space it was made to.
    func changeSpaces(_ body: [String: any Sendable]) async throws -> String {
        struct Payload: Decodable { var id: String }
        return try decode(Payload.self, from: try await send(try request("/api/spaces", method: "POST", body: body))).id
    }
}

/// The Mac's spaces, and which one is open here: that is this phone's own.
@MainActor
@Observable
final class Spaces {
    /// As many as the Mac has room for.
    static let most = 6

    /// As the Mac lists them, with what was changed here on top. Two or more, or none.
    private(set) var list: [Space] = []
    /// A single space has an identity even without a switcher.
    private(set) var implicit: Space = .diri
    /// What to wear until the Mac answers: the look that was on when the app was left.
    private var remembered: SpaceColors?
    private var openID: String? {
        didSet {
            guard openID != oldValue else { return }
            defaults?.set(openID, forKey: Keys.open)
            keepColors()
        }
    }
    /// The session each space was left with.
    @ObservationIgnored private var last: [String: String]
    /// The open session, once its space was opened with it.
    @ObservationIgnored private var followed: String?
    @ObservationIgnored private var told: [Space] = []
    @ObservationIgnored private var changes: [Change] = []
    /// What the next launch wears, once it was written.
    @ObservationIgnored private var kept: Space??
    /// Nil in tests, which keep nothing.
    @ObservationIgnored private let defaults: UserDefaults?

    private enum Keys { static let open = "spaces.open", last = "spaces.last", worn = "spaces.worn" }

    /// A change asked for here, shown until the Mac's own list has it.
    private struct Change {
        let id = UUID()
        var apply: (inout [Space]) -> Void
        var sent = false
    }

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        openID = defaults?.string(forKey: Keys.open)
        last = defaults?.dictionary(forKey: Keys.last) as? [String: String] ?? [:]
        remembered = defaults?.data(forKey: Keys.worn).flatMap { try? JSONDecoder().decode(Space.self, from: $0) }?.colors
    }

    var isOn: Bool { list.count > 1 }
    var place: Int { list.firstIndex { $0.id == openID } ?? 0 }
    var open: Space? { isOn ? list[place] : nil }
    var colors: SpaceColors? { isOn ? list[place].colors : remembered }
    var homes: SpaceHomes? { isOn ? SpaceHomes(list, open: place) : nil }

    subscript(id: String) -> Space? { list.first { $0.id == id } }

    /// The Mac's list, whenever it was read. `heard` is false while it has not answered.
    func take(_ spaces: [Space], heard: Bool, implicit: Space? = nil) {
        guard heard else { return }
        if spaces.count < 2 { self.implicit = implicit ?? spaces.first ?? .diri }
        told = spaces.count > 1 ? spaces : []
        show()
    }

    private func show() {
        changes.removeAll { change in
            guard change.sent else { return false }
            var after = told
            change.apply(&after)
            return after == told
        }
        var next = told
        for change in changes { change.apply(&next) }
        if next.count == 1 { implicit = next[0]; next = [] }
        if !next.isEmpty, openID == nil || !next.contains(where: { $0.id == openID }) {
            // The one that was open is gone: the open session says where to be.
            openID = next[0].id
            followed = nil
        }
        if next != list { list = next }
        if remembered != nil { remembered = nil }
        keepColors()
    }

    /// For the next launch, which has them before the Mac answers.
    private func keepColors() {
        let worn = open.flatMap { $0.colors == nil ? nil : $0 }
        guard let defaults, kept != .some(worn) else { return }
        kept = worn
        defaults.set(worn.flatMap { try? JSONEncoder().encode($0) }, forKey: Keys.worn)
    }

    /// Shows a change before the Mac has made it. The answer takes it back, or
    /// lets go of it once the Mac's list has it too.
    func expect(_ apply: @escaping (inout [Space]) -> Void) -> (_ made: Bool) -> Void {
        let change = Change(apply: apply)
        changes.append(change)
        show()
        return { [weak self] made in
            guard let self, let at = changes.firstIndex(where: { $0.id == change.id }) else { return }
            guard made else { changes.remove(at: at); return show() }
            changes[at].sent = true
            show()
            Task { [weak self] in
                // The Mac may have put it differently.
                try? await Task.sleep(for: .seconds(10))
                guard let self else { return }
                changes.removeAll { $0.id == change.id }
                show()
            }
        }
    }

    /// The session on screen is another one: its space opens with it.
    func follow(_ session: SessionRecord?, find: (String) -> SessionRecord?) {
        guard let session else { followed = nil; return }
        guard isOn, followed != session.id else { return }
        followed = session.id
        let home = list[home(of: session, find: find)].id
        openID = home
        keep(session.id, in: home)
    }

    func home(of session: SessionRecord, find: (String) -> SessionRecord?) -> Int {
        SpaceHomes(list, open: 0).place(of: SpaceHomes.top(of: session, find: find))
    }

    func enter(_ id: String) { if self[id] != nil { openID = id } }

    func lastSession(in id: String) -> String? { last[id] }

    private func keep(_ session: String, in space: String) {
        guard last[space] != session else { return }
        last[space] = session
        defaults?.set(last, forKey: Keys.last)
    }
}

@MainActor
extension AppModel {
    /// The Mac can be asked to change its spaces.
    var takesSpaces: Bool { liveFeatures.contains("spaces") }

    private func home(of session: SessionRecord) -> Int { spaces.home(of: session) { row($0) } }

    /// The live Mac's projects in a space, in the sidebar's order.
    func projects(in space: String) -> [String] {
        guard let homes = spaces.homes, let place = spaces.list.firstIndex(where: { $0.id == space }) else { return [] }
        var seen: Set<String> = []
        return (projectOrder + liveProjects.map(\.id)).filter {
            projects[$0]?.gateway == liveGatewayID && homes.place(of: $0) == place && seen.insert($0).inserted
        }
    }

    /// Where a new session goes: the project last worked on there, or its first.
    func startProject(in space: String) -> String? {
        let inside = projects(in: space)
        if let last = spaces.lastSession(in: space).flatMap(row), inside.contains(last.projectID) { return last.projectID }
        return inside.first
    }

    /// Opens a space with what it was left with: its last session, else its
    /// newest, else a new one in its first project.
    func enter(space id: String) -> SidebarController.Destination? {
        guard let place = spaces.list.firstIndex(where: { $0.id == id }), spaces.open?.id != id else { return nil }
        func listed(_ session: SessionRecord) -> Bool {
            session.settled != true && !session.isArchived && !session.isSnoozed && !session.isAuxiliaryTerminal
        }
        var next = spaces.lastSession(in: id).flatMap(row)
        if let last = next, !listed(last) || home(of: last) != place { next = nil }
        next = next ?? sessions.filter { $0.parentID == nil && $0.parent == nil && listed($0) && home(of: $0) == place }
            .max { ($0.updatedAt, $0.id) < ($1.updatedAt, $1.id) }
        spaces.enter(id)
        return next.map { .session($0.id) } ?? .new(project: startProject(in: id))
    }

    private func change(_ body: [String: any Sendable], _ apply: @escaping (inout [Space]) -> Void) async throws {
        let client = try requireLiveClient()
        let done = spaces.expect(apply)
        do {
            _ = try await client.changeSpaces(body)
            done(true)
        } catch {
            done(false)
            throw error
        }
        await refreshLive()
    }

    func rename(space id: String, _ name: String) async throws {
        try await change(["do": "edit", "id": id, "name": name]) { $0.edit(id) { $0.name = name } }
    }

    func setColor(_ color: String, space id: String) async throws {
        try await change(["do": "edit", "id": id, "color": color]) { $0.edit(id) { $0.color = color } }
    }

    /// Nil is the first letter of its name.
    func setIcon(_ icon: String?, space id: String) async throws {
        try await change(["do": "edit", "id": id, "icon": icon ?? ""]) { $0.edit(id) { $0.icon = icon } }
    }

    /// Nil is the app's own look.
    func setLook(_ look: SpaceLook?, space id: String) async throws {
        try await change(["do": "edit", "id": id, "look": look?.id ?? ""]) {
            $0.edit(id) { ($0.look, $0.light, $0.dark) = (look?.id, look?.light, look?.dark) }
        }
    }

    func move(space id: String, to place: Int) async throws {
        try await change(["do": "place", "id": id, "to": place]) { list in
            guard let at = list.firstIndex(where: { $0.id == id }), list.indices.contains(place) else { return }
            list.insert(list.remove(at: at), at: place)
        }
    }

    /// Its projects go to the space beside it.
    func merge(space id: String) async throws {
        try await change(["do": "merge", "id": id]) { list in
            guard let heir = Self.beside(id, in: list), let at = list.firstIndex(where: { $0.id == id }) else { return }
            let gone = list.remove(at: at)
            list.edit(heir.id) { $0.projects += gone.projects }
        }
    }

    static func beside(_ id: String, in list: [Space]) -> Space? {
        guard list.count > 1, let at = list.firstIndex(where: { $0.id == id }) else { return nil }
        return list[at > 0 ? at - 1 : 1]
    }

    func move(project: String, to space: String) async throws {
        try await change(["do": "move", "id": space, "project": project]) { list in
            for at in list.indices { list[at].projects.removeAll { $0 == project } }
            list.edit(space) { $0.projects.append(project) }
        }
    }

    /// Makes a space for a project. The first one makes two: the rest is in the other.
    func newSpace(with project: String) async throws -> String {
        let id = try await requireLiveClient().changeSpaces(["do": "new", "project": project])
        // The Mac makes it on its next frame, and says so.
        for _ in 0 ..< 12 where spaces[id] == nil {
            await refreshLive()
            if spaces[id] == nil { try await Task.sleep(for: .milliseconds(250)) }
        }
        guard spaces[id] != nil else { throw DiriClient.Failure.http(504, "Your Mac hasn’t made the space yet.") }
        return id
    }
}

private extension [Space] {
    mutating func edit(_ id: String, _ change: (inout Space) -> Void) {
        if let at = firstIndex(where: { $0.id == id }) { change(&self[at]) }
    }
}
