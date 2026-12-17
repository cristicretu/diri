import Foundation
import Observation

/// A note as this phone keeps it: written here first, then matched with the
/// Mac's whenever one answers.
struct LocalNote: Codable, Equatable, Identifiable, Sendable {
    /// Also its session's id on the Mac.
    var id: String
    /// The paired Mac it belongs to. None until one has taken it.
    var gateway: String?
    /// The project's folder there.
    var folder: String?
    var projectID: String
    var project: String?
    var markdown: String
    /// The Mac's version these words started from. None: it has no such note.
    var version: String?
    /// The words here are newer than that.
    var unsaved = true
    var createdAt: Double
    var updatedAt: Double
    /// The Mac's own time for the note when it was last read.
    var readAt: Double?

    /// As on the Mac: the first line when it is a heading.
    var title: String {
        guard let first = markdown.drop(while: \.isNewline).split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first,
              first.hasPrefix("# ") else { return "" }
        return first.dropFirst(2).trimmingCharacters(in: .whitespaces)
    }

    var isBlank: Bool { !markdown.contains { !$0.isWhitespace && $0 != "#" } }

    static func sameWords(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines) == b.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Every note, on this phone. Typing never waits for the Mac and is never
/// lost to it: a save the Mac has not seen is sent as soon as it answers, and
/// one it has changed meanwhile is put to the person.
@MainActor
@Observable
final class NoteStore {
    enum Problem: Equatable {
        /// The Mac is out of reach.
        case away
        /// Its Diri cannot take notes from a phone.
        case old
        case refused(String)
    }

    private(set) var notes: [String: LocalNote] = [:]
    /// Moves when a note's words came from the Mac rather than the editor.
    private(set) var revisions: [String: Int] = [:]
    private(set) var conflicts: [String: DiriClient.Note] = [:]
    private(set) var problems: [String: Problem] = [:]

    /// The Mac a note syncs with, if it answers now; without a name, the one
    /// new sessions go to.
    @ObservationIgnored var reach: (String?) -> (gateway: String, client: DiriClient)? = { _ in nil }
    /// Whether that Mac takes notes written here. Nil when it did not say.
    @ObservationIgnored var takesNotes: (String) async -> Bool? = { _ in nil }
    /// A row the sidebar shows changed.
    @ObservationIgnored var onChange: () -> Void = {}

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var busy: Set<String> = []
    @ObservationIgnored private var again: Set<String> = []
    @ObservationIgnored private var typing: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var unwritten: Set<String> = []
    @ObservationIgnored private var pulling = false
    /// Files left unread where they are. One is put aside before a note is
    /// written in its place.
    @ObservationIgnored private var held: Set<String> = []
    /// When the Mac last agreed: a list fetched before that may lack the note.
    @ObservationIgnored private var agreed: [String: Date] = [:]
    private let pause: Duration

    init(directory: URL, pause: Duration = .milliseconds(800)) {
        self.directory = directory
        self.pause = pause
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "json" {
            load(file)
        }
    }

    private func load(_ file: URL) {
        do {
            let (note, upgraded) = try NoteFile.read(Data(contentsOf: file))
            if note.isBlank, note.version == nil { try? FileManager.default.removeItem(at: file); return }
            notes[note.id] = note
            // Not written: the old file is still good and is read again next time.
            if let upgraded { try? upgraded.write(to: file, options: .atomic) }
        } catch let Stored.Problem.unreadable(reason) {
            Stored.log.error("a note could not be read and was put aside: \(reason, privacy: .public)")
            do { try putAside(file) } catch { held.insert(file.lastPathComponent) }
        } catch {
            // A later build's, or locked just now. It stays where it is.
            Stored.log.error("a note was left unread: \((error as? Stored.Problem).map { "\($0)" } ?? "no access", privacy: .public)")
            held.insert(file.lastPathComponent)
        }
    }

    /// Keeps a file this build cannot use, where no note is ever written.
    private func putAside(_ file: URL) throws {
        let folder = directory.appendingPathComponent("unreadable", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = file.deletingPathExtension().lastPathComponent + "-\(Int(Date.now.timeIntervalSince1970 * 1000)).json"
        try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent(name))
    }

    // MARK: - Writing

    func create(folder: String?, projectID: String, project: String?, gateway: String?) -> LocalNote {
        let now = Date.now.timeIntervalSince1970 * 1000
        let note = LocalNote(id: "note-" + UUID().uuidString.lowercased(), gateway: gateway, folder: folder, projectID: projectID,
                             project: project, markdown: "# ", createdAt: now, updatedAt: now)
        notes[note.id] = note
        onChange()
        return note
    }

    func edit(_ id: String, _ markdown: String) {
        guard var note = notes[id], note.markdown != markdown else { return }
        let title = note.title
        note.markdown = markdown
        note.unsaved = true
        note.updatedAt = Date.now.timeIntervalSince1970 * 1000
        notes[id] = note
        unwritten.insert(id)
        if note.title != title { onChange() }
        typing[id]?.cancel()
        typing[id] = Task {
            // On this phone at once, on the Mac when the typing pauses.
            try? await Task.sleep(for: min(.milliseconds(250), pause))
            guard !Task.isCancelled else { return }
            write(id)
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            typing[id] = nil
            // On its own, so more typing never cancels a save on its way.
            Task { await sync(id); onChange() }
        }
    }

    /// The note is being left, or the app is.
    func flush(_ id: String) {
        guard notes[id] != nil else { return }
        write(id)
        if notes[id]?.unsaved == true {
            typing.removeValue(forKey: id)?.cancel()
            Task { await sync(id); onChange() }
        }
    }

    func flushAll() { unwritten.forEach(flush) }

    /// A note without a word is not kept, as on the Mac.
    func left(_ id: String) {
        if let note = notes[id], note.isBlank, note.version == nil { remove(id); onChange() } else { flush(id) }
    }

    func remove(_ id: String) {
        typing.removeValue(forKey: id)?.cancel()
        unwritten.remove(id)
        notes[id] = nil
        conflicts[id] = nil
        problems[id] = nil
        agreed[id] = nil
        try? FileManager.default.removeItem(at: file(id))
    }

    private func file(_ id: String) -> URL {
        directory.appendingPathComponent((id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id) + ".json")
    }

    private func write(_ id: String) {
        guard let note = notes[id] else { return }
        do {
            let file = file(id)
            if held.contains(file.lastPathComponent) {
                try putAside(file)
                held.remove(file.lastPathComponent)
            }
            try NoteFile.encode(note).write(to: file, options: .atomic)
            unwritten.remove(id)
        } catch {
            problems[id] = .refused("Couldn’t save: \(error.localizedDescription)")
        }
    }

    // MARK: - With the Mac

    /// Matches what this Mac lists with what is here, and sends what it lacks.
    func follow(_ gateway: String, _ rows: [SessionRecord]) {
        var ids: [String] = []
        var listed: Set<String> = []
        for row in rows where row.isNote {
            listed.insert(row.id)
            guard let note = notes[row.id] else {
                // Read and kept, so it opens without the Mac too.
                incoming[row.id] = (gateway, row)
                ids.append(row.id)
                continue
            }
            if note.gateway == gateway, !note.unsaved, note.readAt != row.updatedAt { incoming[row.id] = (gateway, row); ids.append(row.id) }
        }
        for note in notes.values {
            if note.unsaved, !note.isBlank, typing[note.id] == nil, note.gateway == nil || note.gateway == gateway { ids.append(note.id) }
            // Closed or deleted there.
            if !note.unsaved, note.gateway == gateway, !listed.contains(note.id), agreed[note.id].map({ Date.now.timeIntervalSince($0) > 20 }) ?? true {
                remove(note.id)
            }
        }
        waiting.append(contentsOf: ids.filter { !waiting.contains($0) })
        guard !pulling, !waiting.isEmpty else { return }
        pulling = true
        Task {
            while !waiting.isEmpty { await sync(waiting.removeFirst()) }
            pulling = false
            onChange()
        }
    }

    @ObservationIgnored private var waiting: [String] = []
    /// What the list says about notes to be read.
    @ObservationIgnored private var incoming: [String: (gateway: String, row: SessionRecord)] = [:]

    /// A Mac that is no longer paired takes its notes along, except what only
    /// this phone has.
    func forget(gatewaysExcept kept: Set<String>) {
        for note in notes.values {
            guard let gateway = note.gateway, !kept.contains(gateway) else { continue }
            if note.unsaved {
                notes[note.id]?.gateway = nil
                notes[note.id]?.version = nil
                write(note.id)
            } else {
                remove(note.id)
            }
        }
    }

    func sync(_ id: String) async {
        guard !busy.contains(id) else { again.insert(id); return }
        busy.insert(id)
        defer { busy.remove(id) }
        for _ in 0 ..< 4 {
            again.remove(id)
            await match(id)
            guard again.contains(id) else { return }
        }
    }

    private func match(_ id: String) async {
        guard conflicts[id] == nil else { return }
        let row = incoming.removeValue(forKey: id)
        guard let (gateway, client) = reach(row?.gateway ?? notes[id]?.gateway) else {
            if notes[id]?.unsaved == true, notes[id]?.isBlank == false { problems[id] = .away }
            return
        }
        do {
            if let note = notes[id], note.unsaved {
                if note.version == nil { try await give(note, gateway, client) } else { try await save(note, client) }
            } else {
                try await read(id, gateway, client, row?.row)
            }
        } catch let failure as DiriClient.Failure {
            switch failure {
            case .http(404, _) where notes[id]?.unsaved == true && notes[id]?.version != nil:
                // Deleted there while it was being changed here: the words win.
                notes[id]?.version = nil
                again.insert(id)
            case .http(404, _): if notes[id]?.unsaved != true { remove(id) }
            case .http, .conflict: problems[id] = .refused(failure.sentence ?? failure.localizedDescription)
            default: problems[id] = .away
            }
        } catch {
            problems[id] = .away
        }
    }

    private func give(_ note: LocalNote, _ gateway: String, _ client: DiriClient) async throws {
        guard !note.isBlank else { return }
        guard let takes = await takesNotes(gateway) else { problems[note.id] = .away; return }
        guard takes else { problems[note.id] = .old; return }
        let row = try await client.spawnNote(id: String(note.id.dropFirst("note-".count)), folder: note.folder, markdown: note.markdown)
        let there = try await client.note(sessionID: note.id)
        guard var now = notes[note.id] else { return }
        now.gateway = gateway
        now.version = there.version
        now.projectID = row.projectID
        // An earlier try may have arrived with fewer words.
        now.unsaved = !LocalNote.sameWords(there.markdown, now.markdown)
        settle(now, readAt: row.updatedAt)
    }

    private func save(_ note: LocalNote, _ client: DiriClient) async throws {
        let answer = try await client.saveNote(sessionID: note.id, markdown: note.markdown, version: note.version ?? "")
        guard var now = notes[note.id] else { return }
        switch answer {
        case let .saved(version):
            now.version = version
            now.unsaved = now.markdown != note.markdown
            settle(now, readAt: nil)
        case let .conflict(there):
            if LocalNote.sameWords(there.markdown, now.markdown) {
                now.version = there.version
                now.unsaved = false
                settle(now, readAt: nil)
            } else {
                conflicts[note.id] = there
            }
        }
    }

    private func settle(_ note: LocalNote, readAt: Double?) {
        var note = note
        note.readAt = readAt ?? note.readAt
        notes[note.id] = note
        problems[note.id] = nil
        agreed[note.id] = .now
        write(note.id)
        if note.unsaved { again.insert(note.id) }
    }

    private func read(_ id: String, _ gateway: String, _ client: DiriClient, _ row: SessionRecord?) async throws {
        let there = try await client.note(sessionID: id)
        // Typing that began meanwhile goes first; its save finds the change.
        if let now = notes[id], now.unsaved { again.insert(id); return }
        guard var note = notes[id] ?? row.map({
            LocalNote(id: id, gateway: gateway, folder: $0.cwd, projectID: $0.projectID, markdown: "", createdAt: $0.createdAt, updatedAt: $0.updatedAt)
        }) else { return }
        let fresh = note.version != there.version
        if fresh { note.markdown = there.markdown }
        note.version = there.version
        note.unsaved = false
        if let row {
            note.readAt = row.updatedAt
            note.updatedAt = row.updatedAt
            note.projectID = row.projectID
            note.folder = row.cwd
        }
        let changed = notes[id] != note
        notes[id] = note
        problems[id] = nil
        if fresh { revisions[id, default: 0] += 1 }
        if changed { write(id) }
    }

    // MARK: - When both sides changed

    func takeTheirs(_ id: String) {
        guard let there = conflicts.removeValue(forKey: id), var note = notes[id] else { return }
        typing.removeValue(forKey: id)?.cancel()
        note.markdown = there.markdown
        note.unsaved = false
        note.version = there.version
        revisions[id, default: 0] += 1
        settle(note, readAt: nil)
        onChange()
    }

    func keepMine(_ id: String) {
        guard let there = conflicts.removeValue(forKey: id) else { return }
        // Saving against the version just seen replaces it, deliberately.
        notes[id]?.version = there.version
        Task { await sync(id); onChange() }
    }
}

extension LocalNote {
    /// Its row while the Mac does not list it.
    var session: SessionRecord {
        SessionRecord(id: id, kind: .note, cwd: folder ?? "", projectID: projectID, title: title.isEmpty ? "Untitled" : title, status: .idle,
                      createdAt: createdAt, updatedAt: updatedAt, lastSeenAt: updatedAt, pinned: false, noteId: id, surface: .note, origin: .phone)
    }
}
