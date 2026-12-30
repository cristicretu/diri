import Foundation
import Observation

/// Picks up what the share sheet left on this iPhone: sends what the Mac did
/// not get, and puts drafts into the message field they are for. An item is
/// removed once something else holds it: the Mac, or the chat's own outbox.
@MainActor
@Observable
final class ShareInbox {
    static let shared = ShareInbox()

    /// Where a draft goes.
    enum Place: Hashable {
        case chat(String)
        case new
    }

    struct SharedFile: Equatable {
        var url: URL
        var name: String
        var isPicture: Bool
    }

    /// Words for the New page, and what brought them there.
    struct Words: Equatable {
        var key: String
        var text: String
        var folder: String?
        var gateway: String
        var problem: String?
    }

    private(set) var drafts: [ShareItem] = []
    @ObservationIgnored private let box: ShareBox?
    @ObservationIgnored private let chats: ChatRegistry
    @ObservationIgnored private var sending: Task<Void, Never>?
    /// Between two tries, cut short when there may be something new.
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private var wait: Duration = .zero
    @ObservationIgnored var retry: Duration = .seconds(2)

    init(box: ShareBox? = ShareBox.shared, chats: ChatRegistry = .shared) {
        self.box = box
        self.chats = chats
    }

    /// When the app opens, and each time it comes back.
    func look(_ model: AppModel) {
        guard let box else { return }
        box.sweep()
        read()
        wait = retry
        pause?.cancel()
        guard sending == nil else { return }
        sending = Task { [weak self, weak model] in
            await self?.send(model)
            self?.sending = nil
        }
    }

    private func read() {
        let now = box?.items().filter(\.isDraft) ?? []
        if now != drafts { drafts = now }
    }

    /// Writes down what is left of a draft, or that nothing is.
    private func settle(_ item: ShareItem) {
        if item.text.isEmpty, item.files.isEmpty { box?.remove(item.key) } else { try? box?.write(item) }
    }

    // MARK: - Drafts

    private func at(_ place: Place) -> [ShareItem] {
        drafts.filter { $0.chat.map(Place.chat) ?? .new == place }
    }

    func words() -> [Words] {
        at(.new).filter { !$0.text.isEmpty || $0.problem != nil }
            .map { Words(key: $0.key, text: $0.text, folder: $0.start?.folder, gateway: $0.gateway, problem: $0.problem) }
    }

    /// The New page has these words now, and keeps them itself.
    func took(_ words: Words) {
        guard var item = drafts.first(where: { $0.key == words.key }) else { return }
        item.text = ""
        item.problem = nil
        settle(item)
        read()
    }

    /// They stay here until they were sent or taken out of the field.
    func files(_ place: Place) -> [SharedFile] {
        guard let box else { return [] }
        return at(place).flatMap { item in
            item.files.map { SharedFile(url: box.url($0, in: item.key), name: $0.name, isPicture: $0.isPicture) }
        }
    }

    func done(_ file: URL) {
        guard let box else { return }
        for var item in drafts where item.files.contains(where: { box.url($0, in: item.key) == file }) {
            item.files.removeAll { box.url($0, in: item.key) == file }
            try? FileManager.default.removeItem(at: file)
            settle(item)
        }
        read()
    }

    /// A Mac was unpaired: what was meant for it goes with it, as its chats'
    /// unsent words do.
    func forget(gatewaysExcept kept: Set<String>) {
        guard let box else { return }
        for item in box.items() where !kept.contains(item.gateway) { box.remove(item.key) }
        read()
    }

    // MARK: - Sending

    private func send(_ model: AppModel?) async {
        guard let box, let model else { return }
        while true {
            let items = box.items().filter { model.gatewayIDs.contains($0.gateway) && (!$0.isDraft || $0.chat != nil) }
            var left = false
            for item in items where await !deliver(item, box, model) { left = true }
            guard left else { return }
            let pause = Task { [wait] in _ = try? await Task.sleep(for: wait) }
            wait = min(wait * 2, .seconds(15))
            self.pause = pause
            await pause.value
        }
    }

    /// False when it has to be tried again.
    private func deliver(_ item: ShareItem, _ box: ShareBox, _ model: AppModel) async -> Bool {
        guard model.isReachable(item.gateway), let client = model.client(forGateway: item.gateway) else { return false }
        guard let chat = item.chat else {
            switch await ShareDelivery.deliver(item, box: box, client: client) {
            case .sent:
                box.remove(item.key)
                await model.refresh()
            case let .refused(sentence): keep(item, because: sentence)
            case .waiting, .unpaired: return false
            }
            return true
        }
        guard model.hasList(of: item.gateway) else { return false }
        if model.isClosed(chat, on: item.gateway) {
            var moved = item
            moved.chat = nil
            keep(moved, because: "The chat you shared this to was closed.")
            return true
        }
        if item.isDraft {
            guard !item.text.isEmpty else { return true }
            var left = item
            chats.store(for: chat, model: model).addShared(item.text, gateway: item.gateway)
            left.text = ""
            settle(left)
            read()
            return true
        }
        do {
            let ready = try await ShareDelivery.upload(item, box: box, client: client)
            // From here the chat keeps it, under the same id, and shows how it goes.
            chats.store(for: chat, model: model).sendShared(ready.text, id: ready.id, attachments: ready.files.compactMap(\.upload), gateway: ready.gateway)
            box.remove(item.key)
            return true
        } catch {
            guard case let .refused(sentence) = ShareDelivery.outcome(of: error) else { return false }
            var draft = item
            draft.isDraft = true
            draft.problem = sentence
            chats.store(for: chat, model: model).addShared(draft.text, gateway: item.gateway)
            draft.text = ""
            settle(draft)
            read()
            return true
        }
    }

    /// The Mac won't take it as it is, so it goes to the New page to be
    /// looked at.
    private func keep(_ item: ShareItem, because sentence: String) {
        var draft = item
        draft.isDraft = true
        draft.chat = nil
        draft.problem = sentence
        for index in draft.files.indices { draft.files[index].upload = nil }
        // Sent from there it is a new message.
        draft.id = UUID().uuidString
        try? box?.write(draft)
        read()
    }
}
