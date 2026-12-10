import Foundation
import Network
import Observation
import SwiftUI

/// Everything the UI reads. One model, because the daemons are the only source
/// of truth and the phone's job is to mirror them, not to hold opinions.
///
/// Several gateways can be paired ("Mac", "forge"). They are probed together;
/// the highest-priority reachable one is *live* — it answers new-session,
/// agent and folder questions — and sessions are listed from every reachable
/// one, each tagged with where it runs.
@MainActor
@Observable
final class AppModel {
    enum Connection: Equatable {
        case unconfigured
        case connecting
        case online(host: String)
        case offline(String)
    }

    private(set) var connection: Connection = .unconfigured
    private(set) var sessions: [SessionRecord] = []
    private(set) var agents: [DiriClient.AgentReadiness.Item] = []
    private(set) var projects: [String: Project] = [:]
    /// The live gateway's host label.
    private(set) var host: String = ""

    /// The Mac's project order, for the sidebar.
    private(set) var projectOrder: [String] = []

    private(set) var gateways: [Gateway] = []
    private(set) var outcomes: [String: GatewayProbe.Outcome] = [:]
    private(set) var liveGatewayID: String?

    var selectedSessionID: String? {
        didSet { if let oldValue, oldValue != selectedSessionID { notes.left(oldValue) } }
    }
    /// Notes are kept on this phone and matched with the Mac's.
    let notes: NoteStore
    let icons = ProjectIcons()
    /// `-session <id>`, the companion to `-endpoint`: opens straight into one
    /// session so the detail screen can be driven without a human tapping.
    let initialSessionID: String? = {
        guard let index = CommandLine.arguments.firstIndex(of: "-session"),
              index + 1 < CommandLine.arguments.count
        else { return nil }
        return CommandLine.arguments[index + 1]
    }()
    var banner: String?

    private let store: SecretStore
    /// False for a `-endpoint` launch: a seeded gateway is not written back.
    private var persists = true
    private var clients: [String: DiriClient] = [:]
    private var probeClients: [String: DiriClient] = [:]
    private var payloads: [String: DiriClient.SessionsResponse] = [:]
    private var sessionOwner: [String: String] = [:]
    private var eventTasks: [String: Task<Void, Never>] = [:]
    private var pollTask: Task<Void, Never>?
    private var refreshing: Set<String> = []
    /// Something changed while a fetch was under way: its answer may be older.
    private var stale: Set<String> = []
    /// Gateways whose open stream brings every change as a whole row, so the
    /// regular check does not download a long list again and again.
    private var following: Set<String> = []
    private var probing = false
    private var probeQueued = false
    private var active = true
    private let pathMonitor = NWPathMonitor()

    /// How often gateways are re-probed and lists refetched when the event
    /// streams are quiet. The streams are the fast path; this exists so a
    /// silently dropped connection — or a host coming back — is noticed.
    private let backstopInterval: Duration = .seconds(15)
    private let probeTimeout: Duration = .seconds(3)

    init(store: SecretStore = KeychainSecretStore()) {
        self.store = store
        // `-endpoint <enrolment url>` seeds one gateway without going through
        // the keychain, which is how the simulator gets pointed at a real host.
        var isSeeded = false
        if let index = CommandLine.arguments.firstIndex(of: "-endpoint"),
           index + 1 < CommandLine.arguments.count,
           let seeded = DiriClient.Endpoint(enrolmentURL: CommandLine.arguments[index + 1])
        {
            isSeeded = true
            gateways = [Gateway(id: "endpoint", name: Gateway.provisionalName(for: seeded), endpoint: seeded)]
            persists = false
        } else if CommandLine.arguments.contains("-unpaired") {
            // The first screen, for tests: nothing is read or saved.
            isSeeded = true
            persists = false
        } else {
            gateways = GatewayStore.load(from: store)
        }
        // A seeded launch never touches the person's own notes.
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(isSeeded ? "notes-endpoint" : "notes", isDirectory: true)
        if CommandLine.arguments.contains("-forgetNotes"), isSeeded { try? FileManager.default.removeItem(at: folder) }
        notes = NoteStore(directory: folder)
        notes.reach = { [weak self] id in
            guard let self, let gateway = id ?? liveGatewayID, outcomes[gateway]?.isReachable == true, let client = clients[gateway] else { return nil }
            return (gateway, client)
        }
        notes.takesNotes = { [weak self] in await self?.known(features: $0)?.contains("notes") }
        notes.onChange = { [weak self] in self?.rebuild() }
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.active else { return }
                await self.reprobe()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "diri.path"))
        restart()
    }

    var hasGateways: Bool { !gateways.isEmpty }

    var liveGateway: Gateway? { gateways.first { $0.id == liveGatewayID } }

    // MARK: - Gateways

    private func setGateways(_ list: [Gateway]) {
        gateways = list
        notes.forget(gatewaysExcept: Set(list.map(\.id)))
        if persists { GatewayStore.save(list, to: store) }
        restart()
    }

    func removeGateway(_ id: String) {
        setGateways(gateways.filter { $0.id != id })
    }

    /// Moves a gateway to the top: it becomes live whenever it is reachable.
    func preferGateway(_ id: String) {
        guard let index = gateways.firstIndex(where: { $0.id == id }) else { return }
        var list = gateways
        list.insert(list.remove(at: index), at: 0)
        setGateways(list)
    }

    func connect(link: String) async throws {
        guard let candidate = DiriClient.Endpoint(enrolmentURL: link) else {
            throw DiriClient.Failure.http(400, "Not a pairing link.")
        }
        // Verify authenticated Engine access before saving credentials.
        let payload = try await DiriClient(endpoint: candidate, configuration: DiriClient.pairingConfiguration()).sessions()
        try Task.checkCancellation()
        let name = payload.host.isEmpty ? Gateway.provisionalName(for: candidate) : payload.host
        persists = !CommandLine.arguments.contains("-unpaired")
        setGateways(GatewayStore.adding(Gateway(name: name, endpoint: candidate), to: gateways))
    }

    // MARK: - Lifecycle

    private func restart() {
        eventTasks.values.forEach { $0.cancel() }
        eventTasks = [:]
        following = []
        pollTask?.cancel()
        pollTask = nil
        clients = [:]
        probeClients = [:]
        payloads = [:]
        features = [:] // the Mac may have been updated
        outcomes = [:]
        liveGatewayID = nil

        guard !gateways.isEmpty else {
            connection = .unconfigured
            sessions = []
            projectOrder = []
            sessionOwner = [:]
            features = [:]
            agents = []
            projects = [:]
            host = ""
            selectedSessionID = nil
            banner = nil
            return
        }

        for gateway in gateways {
            clients[gateway.id] = DiriClient(endpoint: gateway.endpoint)
            probeClients[gateway.id] = DiriClient(
                endpoint: gateway.endpoint, configuration: DiriClient.probeConfiguration()
            )
        }
        connection = .connecting
        guard active else { return }

        Task { await reprobe() }
        let backstop = backstopInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: backstop)
                guard let self, !Task.isCancelled else { return }
                await self.reprobe()
            }
        }
    }

    func setActive(_ active: Bool) {
        self.active = active
        if active {
            restart()
        } else {
            notes.flushAll()
            eventTasks.values.forEach { $0.cancel() }
            eventTasks = [:]
            pollTask?.cancel()
        }
    }

    /// Probes every gateway, picks the live one, and refetches what is reachable.
    func reprobe() async {
        guard !gateways.isEmpty else { return }
        if probing { probeQueued = true; return }
        probing = true
        defer { probing = false }
        repeat {
            probeQueued = false
            let list = gateways
            let probes = probeClients
            let results = await GatewayProbe.probeAll(list, timeout: probeTimeout) { gateway in
                guard let client = probes[gateway.id] else { return .unreachable("Not configured") }
                do {
                    let health = try await client.health()
                    return .reachable(host: health.host)
                } catch DiriClient.Failure.unauthorized {
                    return .unauthorized
                } catch {
                    return .unreachable(error.localizedDescription)
                }
            }
            guard list == gateways else { continue }
            apply(results)
            await refreshAll()
        } while probeQueued
    }

    private func apply(_ results: [String: GatewayProbe.Outcome]) {
        outcomes = results
        // A migrated or pasted gateway is named after its address until it
        // introduces itself.
        var renamed = gateways
        for index in renamed.indices {
            if case let .reachable(name) = results[renamed[index].id], !name.isEmpty,
               renamed[index].name == Gateway.provisionalName(for: renamed[index].endpoint),
               renamed[index].name != name
            {
                renamed[index].name = name
            }
        }
        if renamed != gateways {
            gateways = renamed
            if persists { GatewayStore.save(renamed, to: store) }
        }

        let previousLive = liveGatewayID
        let live = GatewayProbe.live(gateways, outcomes: results)
        liveGatewayID = live?.id
        if let live {
            host = live.name
            connection = .online(host: live.name)
            banner = nil
        } else {
            host = ""
            let unauthorized = results.values.contains(.unauthorized)
            connection = .offline(unauthorized ? "Token rejected" : "No paired computer answered")
            banner = unauthorized ? "That token was not accepted." : nil
        }
        if previousLive != liveGatewayID { Task { await loadAgents() } }

        for gateway in gateways {
            let reachable = results[gateway.id]?.isReachable == true
            if reachable, eventTasks[gateway.id] == nil, active {
                startEvents(for: gateway.id)
            } else if !reachable {
                eventTasks.removeValue(forKey: gateway.id)?.cancel()
                following.remove(gateway.id)
                payloads.removeValue(forKey: gateway.id)
            }
        }
        rebuild()
    }

    private func startEvents(for id: String) {
        guard let client = clients[id] else { return }
        eventTasks[id] = Task { [weak self] in
            // The stream ends whenever the network moves; re-subscribing in a
            // loop is what makes a tunnel change invisible to the user.
            while !Task.isCancelled {
                for await event in await client.events() {
                    if Task.isCancelled { return }
                    if self?.take(event, from: id) != true { await self?.refresh(gateway: id) }
                    if event.name == "ready" { self?.follow(id) }
                }
                self?.following.remove(id)
                if Task.isCancelled { return }
                // A dropped stream is the first sign a host went away: probe
                // now rather than at the next backstop tick.
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return }
                await self?.reprobe()
            }
        }
    }

    // MARK: - Reads

    func refresh() async {
        await reprobe()
    }

    private func refreshAll() async {
        let ids = gateways.map(\.id).filter {
            outcomes[$0]?.isReachable == true && (payloads[$0] == nil || !following.contains($0))
        }
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { await self.refresh(gateway: id) } }
        }
    }

    /// Applies one changed row without fetching the list, which can be over a
    /// thousand sessions long. False means the list has to be fetched: a Diri
    /// 1.0 row lacks what the list adds to it, and so does anything unknown.
    private func take(_ event: DiriClient.ServerEvent, from id: String) -> Bool {
        if event.name == "turn_finished" { return true }
        guard let payload = payloads[id], let changed = payload.applying(event) else { return false }
        if refreshing.contains(id) { stale.insert(id) }
        payloads[id] = changed
        rebuild()
        return true
    }

    private func follow(_ id: String) {
        if payloads[id]?.sessions.contains(where: { $0.surface != nil }) == true { following.insert(id) }
    }

    private func refresh(gateway id: String) async {
        guard !refreshing.contains(id) else { stale.insert(id); return }
        refreshing.insert(id)
        defer { refreshing.remove(id) }
        repeat {
            stale.remove(id)
            await fetch(gateway: id)
        } while stale.contains(id) && !Task.isCancelled
    }

    private func fetch(gateway id: String) async {
        guard let client = clients[id] else { return }
        do {
            let payload = try await client.sessions()
            guard clients[id] === client, !Task.isCancelled else { return }
            payloads[id] = payload
        } catch DiriClient.Failure.unauthorized {
            guard clients[id] === client else { return }
            outcomes[id] = .unauthorized
            payloads.removeValue(forKey: id)
        } catch {
            guard clients[id] === client, !Task.isCancelled else { return }
            // Keep the last list; the next probe decides whether to fail over.
            return
        }
        rebuild()
    }

    private func rebuild() {
        let ordered = gateways.compactMap { gateway in payloads[gateway.id].map { (gateway, $0) } }
        let merged = Self.merge(ordered)
        sessions = merged.sessions
        projects = merged.projects
        sessionOwner = merged.owner
        projectOrder = merged.projectOrder
        for (gateway, payload) in ordered { notes.follow(gateway.id, payload.sessions) }
        addNotes()
    }

    /// Notes the Mac does not list yet, or cannot be asked about, and words
    /// it has not seen.
    private func addNotes() {
        guard !notes.notes.isEmpty else { return }
        let places = Dictionary(sessions.enumerated().filter(\.element.isNote).map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for note in notes.notes.values {
            if let place = places[note.id] {
                guard note.unsaved else { continue }
                sessions[place].title = note.session.title
                sessions[place].updatedAt = note.updatedAt
                sessions[place].lastSeenAt = note.updatedAt
            } else {
                sessions.append(note.session)
                if let gateway = note.gateway { sessionOwner[note.id] = gateway }
                if projects[note.projectID] == nil, let name = note.project { projects[note.projectID] = Project(id: note.projectID, name: name) }
            }
        }
    }

    struct Merged {
        var sessions: [SessionRecord]
        var projects: [String: Project]
        var owner: [String: String]
        var projectOrder: [String] = []
    }

    /// Joins lists from several gateways, in priority order. Sessions are
    /// tagged with their gateway only when more than one contributes — one
    /// gateway needs no label. An id seen twice belongs to the higher-priority
    /// gateway.
    static func merge(_ lists: [(Gateway, DiriClient.SessionsResponse)]) -> Merged {
        let tagged = lists.count > 1
        var result = Merged(sessions: [], projects: [:], owner: [:])
        for (gateway, payload) in lists {
            for var session in payload.sessions where result.owner[session.id] == nil {
                if tagged { session.gateway = gateway.name }
                result.owner[session.id] = gateway.id
                result.sessions.append(session)
            }
            for var project in payload.projects ?? [] where result.projects[project.id] == nil {
                project.gateway = gateway.id
                result.projects[project.id] = project
            }
            result.projectOrder += payload.sidebar?.projectOrder ?? []
        }
        return result
    }

    private func loadAgents() async {
        guard let client = liveClient else { agents = []; return }
        let result = (try? await client.agents()) ?? []
        guard liveClient === client, !Task.isCancelled else { return }
        agents = result
    }

    private var liveClient: DiriClient? { liveGatewayID.flatMap { clients[$0] } }

    /// The client for a session's own gateway — writes must reach the daemon
    /// that owns the session, whichever gateway is live.
    func client(for sessionID: String) -> DiriClient? {
        sessionOwner[sessionID].flatMap { clients[$0] } ?? liveClient
    }

    private var features: [String: Set<String>] = [:]

    /// What the Mac that owns `sessionID` (or the live one) can do. Asked once
    /// each time the app opens; an unreachable Mac is asked again next time.
    func features(for sessionID: String? = nil) async -> Set<String> {
        guard let gateway = sessionID.flatMap({ sessionOwner[$0] }) ?? liveGatewayID else { return [] }
        return await known(features: gateway) ?? []
    }

    /// Nil when that Mac did not answer.
    private func known(features gateway: String) async -> Set<String>? {
        if let known = features[gateway] { return known }
        guard let client = clients[gateway], let health = try? await client.health() else { return nil }
        let found = Set(health.features ?? [])
        features[gateway] = found
        return found
    }

    func project(of session: SessionRecord) -> String {
        projects[session.projectID]?.displayName ?? (session.cwd as NSString).lastPathComponent
    }

    /// The tile of a project: what the Mac shows for it, or a letter.
    func look(of projectID: String) -> ProjectLook {
        guard let project = projects[projectID] else { return .letter }
        if let style = project.style {
            let glyph = style.icon.flatMap { ProjectStyles.glyphs[$0] == nil ? nil : $0 }, color = style.color.flatMap(ProjectStyles.color)
            if glyph != nil || color != nil { return .style(glyph: glyph, color: color) }
        }
        return icons.image(project, from: project.gateway.flatMap { clients[$0] }).map(ProjectLook.picture) ?? .letter
    }

    /// The sessions this one was started from, outermost first.
    func ancestors(of session: SessionRecord) -> [SessionRecord] {
        var found: [SessionRecord] = [], seen = Set([session.id]), next = session.parentID ?? session.parent
        while let id = next, seen.insert(id).inserted, let parent = self.session(id) {
            found.insert(parent, at: 0)
            next = parent.parentID ?? parent.parent
        }
        return found
    }

    /// Refetches the list of the Mac that owns `sessionID`.
    func refreshOwner(of sessionID: String) async {
        if let owner = sessionOwner[sessionID] { await refresh(gateway: owner) }
    }

    func hosts() async throws -> [DiriClient.Host] {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.hosts()
    }

    func agents(host: String?) async throws -> [DiriClient.AgentReadiness.Item] {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.agents(host: host)
    }

    func directories(host: String?, path: String) async throws -> DiriClient.DirectoryListing {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.directories(host: host, path: path)
    }

    func session(_ id: String) -> SessionRecord? {
        sessions.first { $0.id == id }
    }

    func computerName(of session: SessionRecord) -> String {
        if let host = session.host, !host.isEmpty { return host }
        if let gateway = session.gateway, !gateway.isEmpty { return gateway }
        return host.isEmpty ? "This Mac" : host
    }

    // MARK: - Writes

    private func requireClient(_ id: String) throws -> DiriClient {
        guard let client = client(for: id) else {
            throw DiriClient.Failure.daemonUnreachable("Connect to your Mac first.")
        }
        return client
    }

    func screen(for id: String) async throws -> DiriClient.Screen {
        try await requireClient(id).screen(sessionID: id)
    }

    func diff(for id: String) async throws -> DiriClient.Diff {
        try await requireClient(id).diff(sessionID: id)
    }

    func decide(_ decision: ApprovalDecision, approval: String, note: String? = nil, sessionID: String) async throws {
        defer { Task { await refreshOwner(of: sessionID) } }
        try await requireClient(sessionID).decide(decision, approval: approval, note: note, sessionID: sessionID)
    }

    func dismiss(ask: String, sessionID: String) async throws {
        defer { Task { await refreshOwner(of: sessionID) } }
        try await requireClient(sessionID).dismiss(ask: ask, sessionID: sessionID)
    }

    /// Uploads a picture to the Mac that owns `sessionID`, or the live one.
    func upload(_ jpeg: Data, for sessionID: String?) async throws -> String {
        guard let client = sessionID.flatMap(client(for:)) ?? liveClient else {
            throw DiriClient.Failure.daemonUnreachable("No paired computer answered.")
        }
        return try await client.upload(jpeg)
    }

    func answer(ask: String, answers: [(question: String, labels: [String], text: String?)], sessionID: String) async throws {
        defer { Task { await refreshOwner(of: sessionID) } }
        try await requireClient(sessionID).answer(ask: ask, answers: answers, sessionID: sessionID)
    }

    /// Picks a numbered option in a terminal agent's own menu.
    func pickTerminalOption(_ index: Int, sessionID: String) async throws {
        defer { Task { await refreshOwner(of: sessionID) } }
        try await requireClient(sessionID).input(Array(String(index + 1).utf8), to: sessionID, batchID: UUID().uuidString)
    }

    func stop(_ id: String) async throws {
        try await requireClient(id).stop(sessionID: id)
        await refreshOwner(of: id)
    }

    func settle(_ id: String, _ settled: Bool) async throws {
        try await requireClient(id).settle(sessionID: id, settled)
        await refreshOwner(of: id)
    }

    func models() async throws -> DiriClient.ModelList {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.models()
    }

    func send(_ text: String, to id: String) async throws {
        try await requireClient(id).send(text: text, to: id)
    }

    func send(_ key: TerminalKey, to id: String) async throws {
        try await requireClient(id).send(key: key, to: id)
    }

    func markSeen(_ id: String) async {
        if let note = notes.notes[id], note.version == nil { return }
        guard let client = client(for: id) else { return }
        try? await client.markSeen(sessionID: id)
        if let owner = sessionOwner[id] { await refresh(gateway: owner) }
    }

    func kill(_ id: String) async throws {
        if let note = notes.notes[id], note.version == nil {
            notes.remove(id)
            rebuild()
            return
        }
        guard let client = client(for: id) else { return }
        try await client.kill(sessionID: id)
        notes.remove(id)
        if let owner = sessionOwner[id] { await refresh(gateway: owner) }
    }

    func spawn(kind: String, cwd: String, prompt: String?, host: String? = nil,
               worktree: Bool = false, branch: String? = nil, base: String? = nil,
               start: DiriClient.StartOptions = .init()) async throws -> SessionRecord {
        guard let client = liveClient, let live = liveGatewayID else {
            throw DiriClient.Failure.daemonUnreachable("No paired computer answered.")
        }
        let record = try await client.spawn(kind: kind, cwd: cwd, prompt: prompt,
            host: host, worktree: worktree, branch: branch, base: base, start: start)
        sessionOwner[record.id] = live
        await refresh(gateway: live)
        return record
    }

    /// A new note, at once and on this phone: the Mac gets it with its first
    /// words. Diri 1.0 can only make an empty one itself.
    func newNote(folder: String?) async throws -> SessionRecord {
        if let live = liveGatewayID, let client = liveClient, let folder, let able = await known(features: live), able.isEmpty {
            let record = try await client.spawn(kind: AgentKind.note.id, cwd: folder, prompt: nil)
            sessionOwner[record.id] = live
            await refresh(gateway: live)
            return record
        }
        let project = liveProjects.first { $0.root == folder }
        let note = notes.create(folder: folder, projectID: project?.id ?? folder ?? "none",
                                project: project?.displayName ?? folder.map { ($0 as NSString).lastPathComponent } ?? "No project", gateway: liveGatewayID)
        return note.session
    }

    /// Reads a note the Mac lists that is not on this phone yet.
    func fetchNote(_ id: String) async {
        if let owner = sessionOwner[id], let row = session(id) { notes.follow(owner, sessions.filter { sessionOwner[$0.id] == owner && ($0.id == row.id || $0.isNote) }) }
        await notes.sync(id)
    }

    /// The live gateway's own projects. A note is spawned there, so only its
    /// projects can hold one; another Mac's paths mean nothing to it.
    var liveProjects: [Project] {
        guard let live = liveGatewayID else { return [] }
        return payloads[live]?.projects ?? []
    }

    /// Whether `sessionID` belongs to the live gateway's Mac.
    func isOnLiveGateway(_ sessionID: String) -> Bool {
        liveGatewayID != nil && sessionOwner[sessionID] == liveGatewayID
    }

    /// Directories that already have sessions on the live gateway — almost
    /// always where the next one belongs.
    var recentDirectories: [String] {
        var seen: Set<String> = []
        var result: [String] = []
        let live = sessions.filter { sessionOwner[$0.id] == liveGatewayID }
        for session in live.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            if seen.insert(session.cwd).inserted { result.append(session.cwd) }
            if result.count == 8 { break }
        }
        return result
    }
}
