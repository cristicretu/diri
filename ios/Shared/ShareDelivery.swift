import Foundation

/// Sends one shared item, from the share sheet or from the app. Both may try:
/// the item's id is what the Mac counts, not the attempts.
enum ShareDelivery {
    enum Outcome: Equatable, Sendable {
        /// The Mac has it. The session, when a new one was started.
        case sent(session: String?)
        /// The Mac answered no, in its words. Trying again would not help.
        case refused(String)
        /// Nothing certain came back. It stays, and is tried again under the
        /// same id.
        case waiting
        /// This iPhone's pairing was refused.
        case unpaired
    }

    /// Long enough for a 12 MB file on a slow network, short enough that a
    /// share sheet gives up while someone still watches it.
    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 120
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// Puts the files on the Mac that aren't there yet, one at a time and read
    /// from disk as they go out. Each id is written down as it arrives, so a
    /// later try doesn't send it again.
    static func upload(_ item: ShareItem, box: ShareBox, client: DiriClient) async throws -> ShareItem {
        var item = item
        for index in item.files.indices where item.files[index].upload == nil {
            try Task.checkCancellation()
            let file = item.files[index]
            item.files[index].upload = try await client.upload(file: box.url(file, in: item.key), name: file.isPicture ? nil : file.name)
            try? box.write(item)
        }
        return item
    }

    static func deliver(_ item: ShareItem, box: ShareBox, client: DiriClient) async -> Outcome {
        let hadUploads = item.files.contains { $0.upload != nil }
        let outcome = await attempt(item, box: box, client: client)
        // The Mac may have cleared out a file it was given earlier.
        guard hadUploads, case .refused = outcome else { return outcome }
        var fresh = item
        for index in fresh.files.indices { fresh.files[index].upload = nil }
        try? box.write(fresh)
        return await attempt(fresh, box: box, client: client)
    }

    private static func attempt(_ item: ShareItem, box: ShareBox, client: DiriClient) async -> Outcome {
        do {
            let ready = try await upload(item, box: box, client: client)
            let attachments = ready.files.compactMap(\.upload)
            if let chat = ready.chat {
                try await client.sendMessage(ready.text, to: chat, id: ready.id, attachments: attachments)
                return .sent(session: chat)
            }
            guard let start = ready.start else { return .refused("There is nowhere to send this.") }
            return try await begin(ready, start, attachments, client)
        } catch {
            return outcome(of: error)
        }
    }

    private static func begin(_ item: ShareItem, _ start: ShareItem.Start, _ attachments: [String], _ client: DiriClient) async throws -> Outcome {
        let list = try await client.models()
        guard let model = pick(start.model, from: list) else { return .refused("No agent is set up on your Mac.") }
        var options = DiriClient.StartOptions(surface: "chat", model: model.id, permission: start.permission, id: item.id, attachments: attachments)
        options.effort = start.effort.flatMap { model.efforts?.contains($0) == true ? $0 : nil }
        do {
            let record = try await client.spawn(kind: kind(of: model), cwd: start.folder, prompt: item.text, start: options)
            return .sent(session: record.id)
        } catch DiriClient.Failure.conflict {
            // Started by an earlier try whose answer got lost.
            return .sent(session: nil)
        }
    }

    /// The model asked for, or the first the New page would offer.
    static func pick(_ wanted: String?, from list: DiriClient.ModelList) -> DiriClient.Model? {
        let able = list.models.filter { $0.available != false }
        return able.first { $0.id == wanted } ?? able.first
    }

    static func kind(of model: DiriClient.Model) -> String {
        ["claude": "claude-code", "openai": "codex"][model.provider] ?? model.provider
    }

    static func outcome(of error: Error) -> Outcome {
        switch error {
        case DiriClient.Failure.unauthorized: .unpaired
        case let DiriClient.Failure.http(code, message) where (400 ..< 500).contains(code) && ![408, 429].contains(code):
            .refused(message.isEmpty ? "Your Mac didn't take it." : message)
        case let failure as DiriClient.Failure where failure.isConflict: .refused(failure.sentence ?? "Your Mac didn't take it.")
        case is CocoaError: .refused("A shared file is no longer on this iPhone.")
        default: .waiting
        }
    }
}

private extension DiriClient.Failure {
    var isConflict: Bool { if case .conflict = self { true } else { false } }
}
