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
        didSet {
            if let oldValue, oldValue != selectedSessionID { notes.left(oldValue) }
            followSpace()
        }
    }
    /// Notes are kept on this phone and matched with the Mac's.
    let notes: NoteStore
    let icons: ProjectIcons
    /// The live Mac's spaces (`SpacesAPI.swift`).
    let spaces: Spaces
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
    /// Tests put a stub `URLProtocol` here; nil is the real network.
    private let transport: URLSessionConfiguration?
    /// False for a `-endpoint` launch: a seeded gateway is not written back.
    private var persists = true
    private var clients: [String: DiriClient] = [:]
    private var probeClients: [String: DiriClient] = [:]
    /// The endpoint each client was made for: a gateway whose address and
    /// token are unchanged keeps its clients, and its answers in flight.
    private var clientEndpoints: [String: DiriClient.Endpoint] = [:]
    private var payloads: [String: DiriClient.SessionsResponse] = [:]
    private var sessionOwner: [String: String] = [:]
    /// Each session's place in `sessions`, once asked for; nil after rows
    /// came, went or moved.
    @ObservationIgnored private var places: [String: Int]?
    /// The sessions someone asked for by id. `sessions` changes with every row
    /// on the Mac; an open chat hears only of its own, and of whole lists.
    @ObservationIgnored private var followed: [String: Followed] = [:]
    /// Rises when the lists are joined again, at least at every backstop. What
    /// failed for an open chat (its models, marking it read) is tried again then.
    private var joined = 0

    @MainActor @Observable
    fileprivate final class Followed {
        var record: SessionRecord?
        init(_ record: SessionRecord?) { self.record = record }
    }
    private var eventTasks: [String: Task<Void, Never>] = [:]
    private var pollTask: Task<Void, Never>?
    private var refreshing: Set<String> = []
    /// Something changed while a fetch was under way: its answer may be older.
    private var stale: Set<String> = []
    /// Gateways whose open stream brings every change as a whole row, so the
    /// regular check does not download a long list again and again. Only
    /// after a list fetched *since the stream said "ready"*: otherwise
    /// whatever changed between the last list and the stream is never seen.
    private var following: Set<String> = []
    /// Streams that said "ready" and wait for a list fetched after that.
    private var awaitingList: Set<String> = []
    /// When each gateway stopped answering. Its last list stays a while, so
    /// one missed probe on a weak network does not empty the sidebar.
    private var lostSince: [String: ContinuousClock.Instant] = [:]
    /// Probes or fetches that failed in a row; the next look comes sooner.
    private var failures = 0
    private var probing = false
    private var probeQueued = false
    private var active = true
    private let pathMonitor = NWPathMonitor()

    /// How often gateways are re-probed and lists refetched when the event
    /// streams are quiet. The streams are the fast path; this exists so a
    /// silently dropped connection — or a host coming back — is noticed.
    var backstopInterval: Duration = .seconds(15)
    var probeTimeout: Duration = .seconds(3)
    /// After a failure the next look is this soon, then twice as late each
    /// time, up to `backstopInterval`.
    var firstRetry: Duration = .seconds(1)
    /// How long an unreachable gateway's sessions are still listed.
    var keepUnreachable: Duration = .seconds(60)
    /// How long a dropped event stream waits before it is opened again.
    var streamRetry: Duration = .seconds(2)

    init(store: SecretStore = KeychainSecretStore(), transport: URLSessionConfiguration? = nil) {
        self.store = store
        self.transport = transport
        icons = transport == nil ? ProjectIcons() : ProjectIcons(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("project-icons-\(UUID().uuidString)", isDirectory: true))
        spaces = Spaces(defaults: transport == nil ? .standard : nil)
        // `-endpoint <enrolment url>` seeds one gateway without going through
        // the keychain, which is how the simulator gets pointed at a real host.
        // Each `-endpoint` is one more Mac, for tests of several at once.
        var isSeeded = false
        let arguments = CommandLine.arguments
        let seeded = arguments.indices.dropLast().filter { arguments[$0] == "-endpoint" }
            .compactMap { DiriClient.Endpoint(enrolmentURL: arguments[$0 + 1]) }
        if transport != nil {
            // A test's model: only what the test gives it.
            isSeeded = true
            persists = false
            gateways = GatewayStore.load(from: store)
        } else if !seeded.isEmpty {
            isSeeded = true
            gateways = seeded.enumerated().map { index, endpoint in
                Gateway(id: index == 0 ? "endpoint" : "endpoint-\(index + 1)", name: Gateway.provisionalName(for: endpoint), endpoint: endpoint)
            }
            persists = false
        } else if CommandLine.arguments.contains("-unpaired") {
            // The first screen, for tests: nothing is read or saved.
            isSeeded = true
            persists = false
        } else {
            let paired = GatewayStore.load(from: store)
            gateways = paired
            Outside.loaded(paired, from: store)
        }
        // A seeded launch never touches the person's own notes.
        let folder = transport != nil
            ? FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)", isDirectory: true)
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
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
        let unpaired = !Set(gateways.map(\.id)).isSubset(of: list.map(\.id))
        gateways = list
        notes.forget(gatewaysExcept: Set(list.map(\.id)))
        ChatRegistry.shared.forget(gatewaysExcept: Set(list.map(\.id)))
        if persists {
            GatewayStore.save(list, to: store)
            Outside.changed(list, unpaired: unpaired)
        }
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

    /// The list of gateways changed. A gateway still there keeps its last
    /// list and, when its address and token are the same, its clients: an
    /// answer on its way is not thrown away.
    private func restart() {
        let kept = Set(gateways.map(\.id))
        for (id, task) in eventTasks where clientEndpoints[id] != gateways.first(where: { $0.id == id })?.endpoint {
            task.cancel()
            eventTasks[id] = nil
            following.remove(id)
            awaitingList.remove(id)
        }
        payloads = payloads.filter { kept.contains($0.key) }
        outcomes = outcomes.filter { kept.contains($0.key) }
        lostSince = lostSince.filter { kept.contains($0.key) }
        features = [:] // the Mac may have been updated
        if !kept.contains(liveGatewayID ?? "") { liveGatewayID = nil }

        guard !gateways.isEmpty else {
            stopWatching()
            clients = [:]
            probeClients = [:]
            clientEndpoints = [:]
            connection = .unconfigured
            places = nil
            sessions = []
            tellFollowers()
            projectOrder = []
            sessionOwner = [:]
            features = [:]
            agents = []
            projects = [:]
            spaces.take([], heard: true)
            host = ""
            selectedSessionID = nil
            banner = nil
            return
        }

        var nextClients: [String: DiriClient] = [:], nextProbes: [String: DiriClient] = [:]
        for gateway in gateways {
            if clientEndpoints[gateway.id] == gateway.endpoint, let client = clients[gateway.id], let probe = probeClients[gateway.id] {
                nextClients[gateway.id] = client
                nextProbes[gateway.id] = probe
                continue
            }
            nextClients[gateway.id] = DiriClient(endpoint: gateway.endpoint, configuration: transport.map(Self.copy))
            nextProbes[gateway.id] = DiriClient(
                endpoint: gateway.endpoint, configuration: transport.map(Self.copy) ?? DiriClient.probeConfiguration()
            )
        }
        clients = nextClients
        probeClients = nextProbes
        clientEndpoints = Dictionary(uniqueKeysWithValues: gateways.map { ($0.id, $0.endpoint) })
        if payloads.isEmpty { connection = .connecting }
        rebuild()
        guard active else { return }
        failures = 0
        Task { await reprobe() }
    }

    private static func copy(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        configuration.copy() as? URLSessionConfiguration ?? configuration
    }

    /// Coming back keeps the lists on screen and looks again at once;
    /// leaving stops every stream, retry and check until then.
    func setActive(_ active: Bool) {
        guard active != self.active else { return }
        self.active = active
        if active {
            features = [:] // the Mac may have been updated meanwhile
            failures = 0
            Task { await reprobe() }
        } else {
            notes.flushAll()
            stopWatching()
        }
    }

    private func stopWatching() {
        eventTasks.values.forEach { $0.cancel() }
        eventTasks = [:]
        following = []
        awaitingList = []
        pollTask?.cancel()
        pollTask = nil
    }

    /// The next check: soon after a failure, later each time it fails again,
    /// at the backstop when all is well. Nothing while in the background.
    private func scheduleCheck() {
        pollTask?.cancel()
        pollTask = nil
        guard active, !gateways.isEmpty else { return }
        let delay = failures == 0 ? backstopInterval : min(backstopInterval, firstRetry * (1 << min(failures - 1, 10)))
        pollTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.reprobe()
        }
    }

    private func failed() {
        failures += 1
        scheduleCheck()
    }

    /// Probes every gateway, picks the live one, and refetches what is reachable.
    func reprobe() async {
        guard !gateways.isEmpty, active else { return }
        if probing { probeQueued = true; return }
        probing = true
        defer { probing = false }
        repeat {
            probeQueued = false
            let list = gateways
            let probes = probeClients
            let results = await GatewayProbe.probeAll(list, timeout: probeTimeout) { [weak self] gateway in
                guard let client = probes[gateway.id] else { return .unreachable("Not configured") }
                do {
                    let health = try await client.health()
                    let found = Set(health.features ?? [])
                    await MainActor.run { self?.features[gateway.id] = found }
                    return .reachable(host: health.host)
                } catch DiriClient.Failure.unauthorized {
                    return .unauthorized
                } catch {
                    return .unreachable(error.localizedDescription)
                }
            }
            guard list == gateways else { continue }
            apply(results)
            let fetched = await refreshAll() // a failed fetch counts itself
            let answered = results.values.allSatisfy { if case .unreachable = $0 { false } else { true } }
            if !answered { failures += 1 } else if fetched { failures = 0 }
        } while probeQueued
        scheduleCheck()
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
            if persists {
                GatewayStore.save(renamed, to: store)
                Outside.changed(renamed, unpaired: false)
            }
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

        let now = ContinuousClock.now
        for gateway in gateways {
            let reachable = results[gateway.id]?.isReachable == true
            if reachable {
                lostSince[gateway.id] = nil
                if eventTasks[gateway.id] == nil, active { startEvents(for: gateway.id) }
                continue
            }
            eventTasks.removeValue(forKey: gateway.id)?.cancel()
            following.remove(gateway.id)
            awaitingList.remove(gateway.id)
            let since = lostSince[gateway.id] ?? now
            lostSince[gateway.id] = since
            // A refused token ends the list at once; silence only after a while.
            if results[gateway.id] == .unauthorized || now - since >= keepUnreachable {
                payloads.removeValue(forKey: gateway.id)
            }
        }
        rebuild()
    }

    private func startEvents(for id: String) {
        guard let client = clients[id] else { return }
        let retry = streamRetry, longest = backstopInterval
        eventTasks[id] = Task { [weak self] in
            // The stream ends whenever the network moves; re-subscribing in a
            // loop is what makes a tunnel change invisible to the user.
            var wait = retry
            while !Task.isCancelled {
                let opened = ContinuousClock.now
                for await event in await client.events() {
                    if Task.isCancelled { return }
                    // Whatever changed before the stream opened is only in a
                    // list fetched after it did.
                    if event.name == "ready" { self?.awaitList(id) }
                    if self?.take(event, from: id) != true { await self?.refresh(gateway: id) }
                }
                self?.following.remove(id)
                self?.awaitingList.remove(id)
                if Task.isCancelled { return }
                // A stream that keeps closing at once is not hammered.
                wait = ContinuousClock.now - opened > .seconds(10) ? retry : min(wait * 2, longest)
                // A dropped stream is the first sign a host went away: probe
                // soon rather than at the next backstop tick.
                try? await Task.sleep(for: wait)
                if Task.isCancelled { return }
                await self?.reprobe()
            }
        }
    }

    private func awaitList(_ id: String) {
        following.remove(id)
        awaitingList.insert(id)
    }

    // MARK: - Reads

    func refresh() async {
        await reprobe()
    }

    /// False when a list could not be fetched.
    private func refreshAll() async -> Bool {
        let ids = gateways.map(\.id).filter {
            outcomes[$0]?.isReachable == true && (payloads[$0] == nil || !following.contains($0))
        }
        return await withTaskGroup(of: Bool.self) { group in
            for id in ids { group.addTask { await self.refresh(gateway: id) } }
            return await group.reduce(true) { $0 && $1 }
        }
    }

    /// Applies one changed row without fetching the list, which can be over a
    /// thousand sessions long. False means the list has to be fetched: a Diri
    /// 1.0 row lacks what the list adds to it, and so does anything unknown.
    private func take(_ event: DiriClient.ServerEvent, from id: String) -> Bool {
        if event.name == "turn_finished" { return true }
        var row: SessionRecord?
        guard payloads[id]?.apply(event, changed: &row) == true else { return false }
        if refreshing.contains(id) { stale.insert(id) }
        if let row, replace(row, from: id) { return true }
        rebuild()
        return true
    }

    /// Puts a changed row where it already is in `sessions`: joining every
    /// list again ends the same. False when that is not certain: a row another
    /// Mac's list wins, a note, or words written here that the Mac still lacks.
    private func replace(_ row: SessionRecord, from id: String) -> Bool {
        guard !row.isNote, sessionOwner[row.id] == id, !notes.notes.values.contains(where: \.unsaved),
              let place = place(of: row.id) else { return false }
        var row = row
        row.gateway = sessions[place].gateway
        sessions[place] = row
        followed[row.id]?.record = row
        return true
    }

    /// True when a list arrived. A fetch already under way is asked to fetch
    /// again instead; that is no news yet, so it is false too, and the one
    /// under way reports its own failure.
    @discardableResult
    private func refresh(gateway id: String) async -> Bool {
        guard !refreshing.contains(id) else { stale.insert(id); return false }
        refreshing.insert(id)
        defer { refreshing.remove(id) }
        var fetched: Bool
        repeat {
            stale.remove(id)
            fetched = await fetch(gateway: id)
        } while fetched && stale.contains(id) && !Task.isCancelled
        return fetched
    }

    private func fetch(gateway id: String) async -> Bool {
        guard let client = clients[id] else { return false }
        let afterReady = awaitingList.contains(id)
        do {
            let payload = try await client.sessions()
            // A newer client for this gateway asks again itself.
            guard clients[id] === client else { return true }
            payloads[id] = payload
            if afterReady, awaitingList.remove(id) != nil, payload.sessions.contains(where: { $0.origin == .odin }) {
                following.insert(id)
            }
        } catch DiriClient.Failure.unauthorized {
            guard clients[id] === client else { return true }
            outcomes[id] = .unauthorized
            payloads.removeValue(forKey: id)
        } catch {
            guard clients[id] === client else { return true }
            // Keep the last list, and look again soon rather than at the
            // next backstop.
            if active { failed() }
            return false
        }
        rebuild()
        return true
    }

    private func rebuild() {
        let ordered = gateways.compactMap { gateway in payloads[gateway.id].map { (gateway, $0) } }
        let merged = Self.merge(ordered)
        places = nil
        sessions = merged.sessions
        projects = merged.projects
        sessionOwner = merged.owner
        projectOrder = merged.projectOrder
        for (gateway, payload) in ordered { notes.follow(gateway.id, payload.sessions) }
        addNotes()
        // A Mac that is away for a moment keeps its spaces, as it keeps its list.
        if let live = liveGatewayID { spacesFrom = live }
        let told = spacesFrom.flatMap { payloads[$0] }
        spaces.take(told?.spaces ?? [], heard: told != nil, implicit: told?.implicitSpace)
        followSpace()
        tellFollowers()
    }

    /// The gateway whose spaces are shown.
    @ObservationIgnored private var spacesFrom: String?

    /// The open session's space is the open one, from wherever it was opened.
    private func followSpace() {
        guard let id = selectedSessionID else { return spaces.follow(nil) { _ in nil } }
        // Not listed yet, or not any more: once it is.
        if let session = row(id) { spaces.follow(session) { row($0) } }
    }

    private func tellFollowers() {
        for (id, session) in followed { session.record = row(id) }
        joined += 1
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
                self.places = nil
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
        guard let live = liveGatewayID, let client = liveClient else { agents = []; return }
        _ = await known(features: live)
        let result = (try? await client.agents()) ?? []
        guard liveClient === client, !Task.isCancelled else { return }
        agents = result
    }

    var liveClient: DiriClient? { liveGatewayID.flatMap { clients[$0] } }

    /// Features already reported by the live Mac, observable by views.
    var liveFeatures: Set<String> { liveGatewayID.flatMap { features[$0] } ?? [] }

    /// The client for a session's own gateway — writes must reach the daemon
    /// that owns the session, whichever gateway is live.
    func client(for sessionID: String) -> DiriClient? {
        sessionOwner[sessionID].flatMap { clients[$0] } ?? liveClient
    }

    func gateway(of sessionID: String) -> String? { sessionOwner[sessionID] }

    // MARK: - From outside the app

    /// Rises each time a link opens a session, also the one already chosen.
    private(set) var sessionOpenNonce = 0
    /// Rises each time the usage widget is tapped.
    private(set) var usageOpenNonce = 0

    /// Selects a session and requests bringing it to the front of the phone's sidebar.
    func openSession(_ id: String) {
        selectedSessionID = id
        sessionOpenNonce += 1
    }

    func openUsage() { usageOpenNonce += 1 }

    /// The ids of every paired Mac, in the order they are listed.
    var gatewayIDs: [String] { gateways.map(\.id) }

    /// Macs someone paired, not ones a test launch was given.
    var isPaired: Bool { persists && hasGateways }

    func client(forGateway id: String) -> DiriClient? { clients[id] }

    func isReachable(_ gateway: String) -> Bool { outcomes[gateway]?.isReachable == true }

    func hasList(of gateway: String) -> Bool { payloads[gateway] != nil }

    /// What can be shared to on the Macs that answered.
    func shareMacs() -> [ShareCatalog.Mac] {
        gateways.compactMap { gateway in
            guard let payload = payloads[gateway.id], let known = features[gateway.id], !known.isEmpty else { return nil }
            return ShareCatalog.Mac(id: gateway.id, name: gateway.name, sessions: payload.sessions, projects: payload.projects ?? [], features: known)
        }
    }

    /// That Mac's list is here and the session isn't on it.
    func isClosed(_ sessionID: String, on gateway: String?) -> Bool {
        guard let gateway, let list = payloads[gateway] else { return false }
        return !list.sessions.contains { $0.id == sessionID }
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

    func refreshLive() async {
        if let live = liveGatewayID { await refresh(gateway: live) }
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

    func history(query: String = "", limit: Int = 200) async throws -> DiriClient.HistoryList {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.history(query: query, limit: limit)
    }

    func openHistory(_ item: DiriClient.HistoryItem, mode: String = "default") async throws -> SessionRecord {
        guard let client = liveClient, let live = liveGatewayID else {
            throw DiriClient.Failure.daemonUnreachable("No paired computer answered.")
        }
        let record = try await client.openHistory(key: item.key, kind: item.kind, mode: mode)
        sessionOwner[record.id] = live
        await refresh(gateway: live)
        return record
    }

    func folders(query: String = "", limit: Int = 40) async throws -> DiriClient.FolderList {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.folders(query: query, limit: limit)
    }

    func openFolder(_ path: String) async throws -> DiriClient.OpenedFolder {
        guard let client = liveClient, let live = liveGatewayID else {
            throw DiriClient.Failure.daemonUnreachable("No paired computer answered.")
        }
        let opened = try await client.openFolder(path: path)
        Task { await self.refresh(gateway: live) }
        return opened
    }

    /// One session. Whoever reads it here does not hear of changes to others.
    func session(_ id: String) -> SessionRecord? {
        _ = joined
        if let session = followed[id] { return session.record }
        let session = Followed(row(id))
        followed[id] = session
        return session.record
    }

    /// The same for a list, which follows `sessions` anyway.
    func row(_ id: String) -> SessionRecord? {
        let list = sessions
        return place(of: id).map { list[$0] }
    }

    /// Where a session is in `sessions`: asked for each row of the sidebar.
    private func place(of id: String) -> Int? {
        let known = places ?? Dictionary(sessions.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        places = known
        return known[id]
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

    /// Uploads something the share sheet left, straight from its file.
    func upload(_ file: ShareInbox.SharedFile, for sessionID: String?) async throws -> String {
        guard let client = sessionID.flatMap(client(for:)) ?? liveClient else {
            throw DiriClient.Failure.daemonUnreachable("No paired computer answered.")
        }
        guard file.isPicture || liveFeaturesInclude("uploadFiles", for: sessionID) else {
            throw DiriClient.Failure.http(400, "Update Diri on your Mac to send files that aren’t pictures.")
        }
        return try await client.upload(file: file.url, name: file.isPicture ? nil : file.name)
    }

    private func liveFeaturesInclude(_ feature: String, for sessionID: String?) -> Bool {
        (sessionID.flatMap { sessionOwner[$0] } ?? liveGatewayID).flatMap { features[$0] }?.contains(feature) == true
    }

    func answer(ask: String, answers: [(question: String, labels: [String], text: String?)], sessionID: String) async throws {
        defer { Task { await refreshOwner(of: sessionID) } }
        try await requireClient(sessionID).answer(ask: ask, answers: answers, sessionID: sessionID)
    }

    func answer(_ ask: AgentAsk, _ answers: [(question: String, labels: [String], text: String?)], sessionID: String) async throws {
        defer { Task { await refreshOwner(of: sessionID) } }
        try await requireClient(sessionID).answer(ask, answers, sessionID: sessionID)
    }

    func stop(_ id: String) async throws {
        try await requireClient(id).stop(sessionID: id)
        await refreshOwner(of: id)
    }

    func plan(_ action: String, sessionID: String) async throws {
        defer { Task { await refreshOwner(of: sessionID) } }
        try await requireClient(sessionID).plan(action, sessionID: sessionID)
    }

    func settle(_ id: String, _ settled: Bool) async throws {
        try await requireClient(id).settle(sessionID: id, settled)
        await refreshOwner(of: id)
    }

    func pin(_ id: String, _ pinned: Bool) async throws {
        try await requireClient(id).pin(pinned, sessionID: id)
        await refreshOwner(of: id)
    }

    func rename(_ id: String, title: String) async throws {
        try await requireClient(id).rename(title, sessionID: id)
        await refreshOwner(of: id)
    }

    func markUnread(_ id: String) async throws {
        try await requireClient(id).markUnread(sessionID: id)
        await refreshOwner(of: id)
    }

    func snooze(_ id: String, until unixSeconds: Int64) async throws {
        try await requireClient(id).snooze(until: unixSeconds, sessionID: id)
        await refreshOwner(of: id)
    }

    func setPermission(_ mode: String, for id: String) async throws {
        try await requireClient(id).setPermission(mode, sessionID: id)
        await refreshOwner(of: id)
    }

    func usage() async throws -> DiriClient.UsageSummary {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.usage()
    }

    func liveStreams() async throws -> [DiscoveredLiveStream] {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.liveStreams()
    }

    func startLiveStream(windowID: UInt32, maxFPS: Int = 30, maxWidth: Int = 1280, interactive: Bool = true) async throws -> DiscoveredLiveStream {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.startLiveStream(windowID: windowID, maxFPS: maxFPS, maxWidth: maxWidth, interactive: interactive)
    }

    func setModel(_ modelID: String, effort: String? = nil, speed: String? = nil, for id: String) async throws {
        try await requireClient(id).setModel(modelID, effort: effort, speed: speed, sessionID: id)
        await refreshOwner(of: id)
    }

    func steerQueued(_ messageID: String, sessionID: String) async throws {
        try await requireClient(sessionID).steerQueued(messageID, sessionID: sessionID)
        await refreshOwner(of: sessionID)
    }

    func editQueued(_ messageID: String, text: String, sessionID: String) async throws {
        try await requireClient(sessionID).editQueued(messageID, text: text, sessionID: sessionID)
        await refreshOwner(of: sessionID)
    }

    func models(for sessionID: String? = nil) async throws -> DiriClient.ModelList {
        guard let client = sessionID.flatMap(client(for:)) ?? liveClient else {
            throw DiriClient.Failure.daemonUnreachable("No paired computer answered.")
        }
        return try await client.models()
    }

    func skills(for id: String, modelID: String? = nil) async throws -> DiriClient.SkillList {
        try await requireClient(id).skills(sessionID: id, model: modelID)
    }

    func skills(in folder: String?, modelID: String?, agent: String?) async throws -> DiriClient.SkillList {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.skills(cwd: folder, model: modelID, agent: agent)
    }

    func expandSkill(_ name: String, for id: String) async throws -> DiriClient.ExpandedSkill {
        try await requireClient(id).expandSkill(name, sessionID: id)
    }

    func expandSkill(_ name: String, in folder: String?) async throws -> DiriClient.ExpandedSkill {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.expandSkill(name, cwd: folder)
    }

    func mentions(_ query: String, for id: String) async throws -> DiriClient.MentionList {
        try await requireClient(id).mentions(query, sessionID: id)
    }

    func mentions(_ query: String, in folder: String) async throws -> DiriClient.MentionList {
        guard let client = liveClient else { throw DiriClient.Failure.daemonUnreachable("No paired computer answered.") }
        return try await client.mentions(query, cwd: folder)
    }

    func send(_ text: String, to id: String, paste: Bool = false) async throws {
        try await requireClient(id).send(text: text, to: id, paste: paste)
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
        let owner = sessionOwner[id]
        try await client.kill(sessionID: id)
        TerminalRegistry.shared.remove(id)
        notes.remove(id)
        if let owner { await refresh(gateway: owner) }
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

    /// A Mac's accounts and sign-ins (`AccountsAPI.swift`): the one that owns
    /// `sessionID`, or the live one.
    func accountsClient(for sessionID: String? = nil) throws -> DiriClient {
        guard let client = sessionID.flatMap(client(for:)) ?? liveClient else {
            throw DiriClient.Failure.daemonUnreachable("No paired computer answered.")
        }
        return client
    }

    /// Opens the terminal an agent's own login runs in.
    func startSignIn(_ login: AgentLogin, for sessionID: String?) async throws -> SessionRecord {
        let owner = sessionID.flatMap { sessionOwner[$0] } ?? liveGatewayID
        let record = try await accountsClient(for: sessionID).startSignIn(login)
        if let owner {
            sessionOwner[record.id] = owner
            await refresh(gateway: owner)
        }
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
        let live = sessions.filter { $0.spaceID == nil && sessionOwner[$0.id] == liveGatewayID }
        for session in live.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            if seen.insert(session.cwd).inserted { result.append(session.cwd) }
            if result.count == 8 { break }
        }
        return result
    }
}
