import Foundation
import Observation

/// The share sheet, apart from how it looks.
@MainActor
@Observable
final class ShareModel {
    enum Phase: Equatable {
        case reading
        case editing
        case sending
        /// It stays on this iPhone until diri is opened.
        case kept(String)
        /// Nothing left to do here.
        case done
        /// Nothing can be shared, and why.
        case unusable(String)
    }

    private(set) var phase = Phase.reading
    private(set) var content = SharedContent()
    private(set) var catalog = ShareCatalog()
    /// Macs that didn't answer just now.
    private(set) var silent: Set<String> = []
    /// The Mac's no to the last try.
    private(set) var refusal: String?
    /// The model a new chat starts with, by Mac.
    private(set) var models: [String: String] = [:]
    var line = ""
    var target: ShareCatalog.Target? { didSet { if target != oldValue { refusal = nil } } }

    @ObservationIgnored private let box: ShareBox?
    @ObservationIgnored private let gateways: [Gateway]
    @ObservationIgnored private let transport: URLSessionConfiguration?
    @ObservationIgnored private var key: String?

    init(box: ShareBox? = .shared, gateways: [Gateway] = SharedPairing.gateways(), transport: URLSessionConfiguration? = nil) {
        self.box = box
        self.gateways = gateways
        self.transport = transport
    }

    var macs: [ShareCatalog.Mac] { catalog.macs.filter(\.takesShares) }
    var mac: ShareCatalog.Mac? { target.flatMap { target in macs.first { $0.id == target.gateway } } }
    var chat: ShareCatalog.Chat? { target?.chat.flatMap { id in mac?.chats.first { $0.id == id } } }
    var folder: ShareCatalog.Folder? { target?.folder.flatMap { path in mac?.folders.first { $0.path == path } } }

    /// Where the shared files are while the sheet is open.
    var folderOnDisk: URL? { key.flatMap { key in box?.folder(key) } }

    // MARK: - Opening

    func open(_ read: @MainActor (ShareBox, String) async -> SharedContent) async {
        guard let box else { phase = .unusable("This build of diri can’t take shares."); return }
        guard !gateways.isEmpty else { phase = .unusable("Open diri and connect your Mac first."); return }
        catalog = ShareCatalog.load(box).keeping(gateways.map(\.id))
        target = catalog.last
        checkTarget()
        do {
            let key = try box.begin()
            self.key = key
            async let looked: Void = refresh()
            content = await read(box, key)
            phase = content.isEmpty ? .unusable(content.problems.first ?? "There is nothing here to share.") : .editing
            await looked
        } catch {
            phase = .unusable("There isn’t enough space on this iPhone.")
        }
    }

    /// Never sends to a chat that is no longer listed.
    private func checkTarget() { if chat == nil, folder == nil { target = nil } }

    private func client(_ gateway: Gateway, _ configuration: URLSessionConfiguration) -> DiriClient {
        DiriClient(endpoint: gateway.endpoint, configuration: transport ?? configuration)
    }

    private func refresh() async {
        let wanted = catalog.start.model
        await withTaskGroup(of: (Gateway, ShareCatalog.Mac?, String?).self) { group in
            for gateway in gateways {
                let probe = client(gateway, DiriClient.probeConfiguration()), client = client(gateway, ShareDelivery.configuration())
                group.addTask {
                    guard let health = try? await probe.health(), let list = try? await client.sessions() else { return (gateway, nil, nil) }
                    let mac = ShareCatalog.Mac(id: gateway.id, name: health.host.isEmpty ? gateway.name : health.host, sessions: list.sessions,
                                               projects: list.projects ?? [], features: Set(health.features ?? []))
                    let model = mac.takesShares ? (try? await client.models()).flatMap { ShareDelivery.pick(wanted, from: $0)?.title.text } : nil
                    return (gateway, mac, model)
                }
            }
            for await (gateway, mac, model) in group {
                guard let mac else { silent.insert(gateway.id); continue }
                catalog.put(mac)
                models[gateway.id] = model
            }
        }
        catalog = catalog.keeping(gateways.map(\.id))
        if target == nil { target = catalog.last }
        checkTarget()
        catalog.save(box)
    }

    // MARK: - What can be done

    /// What the shared files need and the chosen Mac can't do yet.
    var obstacle: String? {
        guard let mac else { return nil }
        if content.files.contains(where: { !$0.isPicture }), !mac.takesFiles { return "Update diri on \(mac.name) to share files that aren’t pictures." }
        return nil
    }

    /// The agent's question would take the message as its answer.
    var mustWait: Bool { chat?.isAsking == true }
    var canSend: Bool { phase == .editing && target != nil && obstacle == nil && !mustWait }
    var canSave: Bool { phase == .editing && target != nil }

    /// A line under the message, when there is something to know first.
    var note: String? {
        if let refusal { return refusal }
        if let obstacle { return obstacle }
        if mustWait { return "This chat is waiting for your answer. Save this as a draft and send it after." }
        if let mac, silent.contains(mac.id) { return "\(mac.name) isn’t answering. diri will send this when you next open it." }
        return content.problems.isEmpty ? nil : content.problems.joined(separator: "\n")
    }

    static func permission(_ id: String?) -> String {
        switch id {
        case "auto": "Auto"
        case "ask": "Ask first"
        case "plan": "Plan"
        default: "Full access"
        }
    }

    /// How a new chat would start: the agent, and what it may do unasked.
    var startsWith: String? {
        guard let target, target.folder != nil else { return nil }
        return [models[target.gateway], Self.permission(catalog.start.permission)].compactMap { $0 }.joined(separator: ", ")
    }

    // MARK: - Doing it

    private func keep(isDraft: Bool) throws -> (ShareItem, ShareBox) {
        guard let box, let key, let target else { throw CocoaError(.fileNoSuchFile) }
        let start = target.folder.map {
            ShareItem.Start(folder: $0, model: catalog.start.model, effort: catalog.start.effort, permission: catalog.start.permission ?? "full")
        }
        let item = try box.commit(ShareItem(key: key, gateway: target.gateway, chat: target.chat, start: start, isDraft: isDraft,
                                            text: content.message(line), files: content.files))
        self.key = item.key
        catalog.last = target
        catalog.save(box)
        return (item, box)
    }

    func send() async {
        guard canSend, let gateway = gateways.first(where: { $0.id == target?.gateway }) else { return }
        refusal = nil
        phase = .sending
        do {
            let (item, box) = try keep(isDraft: false)
            let name = mac?.name ?? gateway.name
            let kept = "\(name) isn’t answering. diri will send this when you next open it."
            // A silent Mac is noticed in seconds, not after the upload.
            do { _ = try await client(gateway, DiriClient.probeConfiguration()).health() } catch DiriClient.Failure.unauthorized {
                phase = .kept("\(name) no longer accepts this iPhone. Connect it again in diri, and this will be sent.")
                return
            } catch {
                phase = .kept(kept)
                return
            }
            switch await ShareDelivery.deliver(item, box: box, client: client(gateway, ShareDelivery.configuration())) {
            case .sent:
                box.remove(item.key)
                phase = .done
            case let .refused(sentence):
                refusal = sentence
                phase = .editing
            case .waiting: phase = .kept(kept)
            case .unpaired: phase = .kept("\(name) no longer accepts this iPhone. Connect it again in diri, and this will be sent.")
            }
        } catch {
            refusal = "There isn’t enough space on this iPhone."
            phase = .editing
        }
    }

    func saveDraft() {
        guard canSave else { return }
        do {
            _ = try keep(isDraft: true)
            phase = .done
        } catch {
            refusal = "There isn’t enough space on this iPhone."
        }
    }

    /// Nothing was sent and nobody wants it.
    func discard() {
        if let key { box?.remove(key) }
    }
}
