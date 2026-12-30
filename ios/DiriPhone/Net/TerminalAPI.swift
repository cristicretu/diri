import Foundation

/// The terminal-stream endpoints. Decoding happens on the client's actor, so
/// the main thread only ever sees finished values.
extension DiriClient {
    enum TerminalEvent: Sendable {
        case snapshot(GridSnapshot)
        case diff(GridDiff)
        case exit
        /// A program asked for a web page, and the command was typed here.
        case open(TerminalPage)
    }

    struct TerminalPage: Decodable, Sendable {
        /// Grows with every page, so one sent twice is opened once.
        var id: Int64
        var url: URL
    }

    func grid(sessionID: String) async throws -> GridSnapshot {
        try decode(GridSnapshot.self, from: try await send(try request("/api/session/\(escape(sessionID))/grid")))
    }

    func history(sessionID: String, before: Int, limit: Int) async throws -> HistoryPage {
        let path = "/api/session/\(escape(sessionID))/history?before=\(before)&limit=\(limit)"
        return try decode(HistoryPage.self, from: try await send(try request(path)))
    }

    /// Raw bytes to the PTY, exactly as typed. `batchID` names the batch so
    /// a resend after a lost reply is written once; the result says whether
    /// this gateway honours that, since an older one would write it twice.
    @discardableResult
    func input(_ bytes: [UInt8], to sessionID: String, batchID: String) async throws -> Bool {
        let path = "/api/session/\(escape(sessionID))/input"
        let body: [String: Any] = ["data": Data(bytes).base64EncodedString(), "id": batchID]
        let reply = try await send(try request(path, method: "POST", body: body))
        return (try? JSONSerialization.jsonObject(with: reply) as? [String: Any])?["once"] as? Bool ?? false
    }

    /// However the agent that asked is answered.
    func answer(_ ask: AgentAsk, _ answers: [(question: String, labels: [String], text: String?)], sessionID: String) async throws {
        guard ask.isTerminalMenu else { return try await answer(ask: ask.id, answers: answers, sessionID: sessionID) }
        guard let label = answers.first?.labels.first,
              let index = ask.questions.first?.options.firstIndex(where: { $0.label == label }) else { return }
        try await input(Array(String(index + 1).utf8), to: sessionID, batchID: UUID().uuidString)
    }

    /// Wheel notches over a full-screen program; the Engine encodes them for
    /// the program's mouse mode (or as arrows under alternate scroll).
    func scroll(sessionID: String, up: Bool, lines: Int, col: Int, row: Int) async throws {
        let path = "/api/session/\(escape(sessionID))/scroll"
        _ = try await send(try request(path, method: "POST", body: [
            "up": up, "lines": lines, "col": max(0, col), "row": max(0, row),
        ]))
    }

    /// Hands the terminal back to the Mac: it sizes it to its pane again.
    func refit(sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/refit", method: "POST"))
    }

    func resize(sessionID: String, cols: Int, rows: Int) async throws {
        let path = "/api/session/\(escape(sessionID))/resize"
        _ = try await send(try request(path, method: "POST", body: ["cols": cols, "rows": rows]))
    }

    /// Whether this gateway serves the terminal stream at all. An older
    /// `diri-web` answers 404, and the phone falls back to polling `/screen`.
    enum StreamOutcome: Sendable { case ended, unsupported, unauthorized, refused(String) }

    /// The live grid. The first event is a full snapshot; diffs follow. The
    /// stream ends when the connection drops — the caller reconnects and gets
    /// a fresh snapshot, so a missed diff can never leave the screen wrong.
    func terminalStream(sessionID: String) -> (AsyncStream<TerminalEvent>, Task<StreamOutcome, Never>) {
        var continuation: AsyncStream<TerminalEvent>.Continuation!
        let stream = AsyncStream<TerminalEvent>(bufferingPolicy: .unbounded) { continuation = $0 }
        let output = continuation!
        let task = Task<StreamOutcome, Never> {
            defer { output.finish() }
            do {
                var request = try request("/api/session/\(escape(sessionID))/stream?pages=1")
                request.timeoutInterval = 60
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else { return .ended }
                if http.statusCode == 404 { return .unsupported }
                if http.statusCode == 401 { return .unauthorized }
                guard http.statusCode == 200 else {
                    var body = Data()
                    for try await byte in bytes.prefix(4096) { body.append(byte) }
                    return Failure.sentence(in: body).map(StreamOutcome.refused) ?? .ended
                }
                var parser = SSEParser()
                let decoder = JSONDecoder()
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    for event in parser.feed(line) {
                        let data = Data(event.data.utf8)
                        switch event.name {
                        case "snapshot":
                            if let value = try? decoder.decode(GridSnapshot.self, from: data) { output.yield(.snapshot(value)) }
                        case "diff":
                            if let value = try? decoder.decode(GridDiff.self, from: data) { output.yield(.diff(value)) }
                        case "exit":
                            output.yield(.exit)
                        case "open":
                            if let value = try? decoder.decode(TerminalPage.self, from: data) { output.yield(.open(value)) }
                        default:
                            break
                        }
                    }
                }
            } catch {
                // Dropped; the caller reconnects.
            }
            return .ended
        }
        output.onTermination = { _ in task.cancel() }
        return (stream, task)
    }
}
