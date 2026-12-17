import XCTest
@testable import DiriPhone

/// The store against a Mac made of a dictionary.
@MainActor
final class NoteStoreTests: XCTestCase {
    private var folder: URL!
    private var store: NoteStore!
    private var online = true
    private var takes: Bool? = true
    private var client: DiriClient!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        MacStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MacStub.self]
        client = DiriClient(endpoint: .init(enrolmentURL: "http://mac.test:7380/?token=t")!, configuration: configuration)
        online = true
        takes = true
        store = open()
    }

    override func tearDown() async throws {
        quit()
        try? FileManager.default.removeItem(at: folder)
    }

    /// What a store still had to send goes nowhere, as when the app is gone.
    private func quit() {
        store?.reach = { _ in nil }
        store?.takesNotes = { _ in nil }
    }

    private func open() -> NoteStore {
        quit()
        let store = NoteStore(directory: folder, pause: .seconds(600))
        store.reach = { [unowned self] id in online ? (id ?? "mac", client) : nil }
        store.takesNotes = { [unowned self] _ in takes }
        return store
    }

    private func write(_ text: String) -> String {
        let note = store.create(folder: "/w/harbor", projectID: "/w/harbor", project: "harbor", gateway: nil)
        store.edit(note.id, text)
        return note.id
    }

    func testOfflineNoteSurvivesAndArrivesOnce() async throws {
        online = false
        let id = write("# Train\n\nCall the bank")
        await store.sync(id)
        XCTAssertEqual(store.problems[id], .away)
        store.flush(id)
        store = open() // the app was quit
        XCTAssertEqual(store.notes[id]?.markdown, "# Train\n\nCall the bank")
        XCTAssertEqual(store.notes[id]?.session.title, "Train")
        online = true
        MacStub.losesNextAnswer = true // it arrived, the answer did not
        await store.sync(id)
        XCTAssertEqual(store.notes[id]?.unsaved, true)
        store.edit(id, "# Train\n\nCall the bank today")
        await store.sync(id)
        XCTAssertEqual(store.notes[id]?.unsaved, false)
        XCTAssertNil(store.problems[id])
        XCTAssertEqual(store.notes[id]?.gateway, "mac")
        XCTAssertEqual(MacStub.notes.mapValues(\.markdown), [id: "# Train\n\nCall the bank today"])
    }

    // MARK: - Files

    /// A file an app from before versions left, typed out here so no change
    /// to the live type can change it.
    private static let old = ##"{"id":"note-old","gateway":"mac","folder":"/w/harbor","projectID":"/w/harbor","project":"harbor","markdown":"# Train\n\nCall the bank \u2708","version":"v7","unsaved":true,"createdAt":1700000000123.5,"updatedAt":1700000000456.25,"readAt":1700000000001}"##

    private func put(_ text: String, _ name: String) -> URL {
        let file = folder.appendingPathComponent(name)
        try! Data(text.utf8).write(to: file)
        return file
    }

    private var aside: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("unreadable").path)) ?? []
    }

    func testANoteFromBeforeVersionsIsBroughtForward() throws {
        let file = put(Self.old, "note%2Dold.json")
        let expected = LocalNote(id: "note-old", gateway: "mac", folder: "/w/harbor", projectID: "/w/harbor", project: "harbor",
                                 markdown: "# Train\n\nCall the bank ✈", version: "v7", unsaved: true,
                                 createdAt: 1_700_000_000_123.5, updatedAt: 1_700_000_000_456.25, readAt: 1_700_000_000_001)
        XCTAssertEqual(open().notes["note-old"], expected)
        XCTAssertEqual(try Stored.version(of: Data(contentsOf: file)), 1, "written back with its version")
        XCTAssertEqual(open().notes["note-old"], expected, "and read the same from it")
        XCTAssertEqual(aside, [])
        // Someone who goes back to an older Diri still has their notes.
        XCTAssertEqual(NoteFile.migrate0To1(try JSONDecoder().decode(NoteFile.V0.self, from: Data(contentsOf: file))), expected)
    }

    func testEveryFieldMayBeMissingThatCouldBe() throws {
        _ = put(#"{"id":"n","projectID":"p","markdown":"one","unsaved":false,"createdAt":1,"updatedAt":2}"#, "n.json")
        XCTAssertEqual(open().notes["n"], LocalNote(id: "n", projectID: "p", markdown: "one", unsaved: false, createdAt: 1, updatedAt: 2))
    }

    func testANoteThatCannotBeReadIsPutAside() throws {
        let cut = String(Self.old.dropLast(40))
        _ = put(cut, "note%2Dold.json")
        _ = put(#"{"schemaVersion":1,"id":"b"}"#, "b.json")
        _ = put(Self.old.replacingOccurrences(of: "note-old", with: "fine"), "fine.json")
        store = open()
        XCTAssertEqual(store.notes.keys.sorted(), ["fine"], "the others still open")
        XCTAssertEqual(aside.count, 2)
        let kept = try XCTUnwrap(aside.first { $0.hasPrefix("note%2Dold-") })
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("unreadable/" + kept), encoding: .utf8), cut, "byte for byte")
        XCTAssertEqual(open().notes.keys.sorted(), ["fine"])
        XCTAssertEqual(aside.count, 2, "once")
    }

    /// The Mac still lists the note, so it is read again and saved over a file
    /// only a later Diri understands: that file is put aside first.
    func testANoteFromALaterDiriIsNotOverwritten() async throws {
        let later = #"{"schemaVersion":2,"id":"note-7","pages":["words only here"]}"#
        let file = put(later, "note%2D7.json")
        store = open()
        XCTAssertNil(store.notes["note-7"])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), later, "left where the later one finds it")
        XCTAssertEqual(aside, [])

        MacStub.notes["note-7"] = .init(markdown: "# Plan", version: "a")
        store.follow("mac", [row("note-7", 1)])
        await settled { self.store.notes["note-7"] != nil }
        XCTAssertEqual(try NoteFile.read(Data(contentsOf: file)).note.markdown, "# Plan")
        XCTAssertEqual(try aside.map { try String(contentsOf: folder.appendingPathComponent("unreadable/" + $0), encoding: .utf8) }, [later])
    }

    func testAnOldMacKeepsTheNoteHere() async {
        takes = false
        let id = write("# Idea")
        await store.sync(id)
        XCTAssertEqual(store.problems[id], .old)
        XCTAssertTrue(MacStub.notes.isEmpty)
        takes = true // updated
        await store.sync(id)
        XCTAssertEqual(MacStub.notes[id]?.markdown, "# Idea")
        XCTAssertNil(store.problems[id])
    }

    func testBothSidesChanged() async {
        let id = write("one")
        await store.sync(id)
        MacStub.notes[id] = .init(markdown: "theirs", version: "m1")
        store.edit(id, "mine")
        await store.sync(id)
        XCTAssertEqual(store.conflicts[id]?.markdown, "theirs")
        XCTAssertEqual(MacStub.notes[id]?.markdown, "theirs", "nothing is replaced unasked")
        store.keepMine(id)
        await settled { MacStub.notes[id]?.markdown == "mine" }
        MacStub.notes[id] = .init(markdown: "again", version: "m2")
        store.edit(id, "mine too")
        await store.sync(id)
        let before = store.revisions[id] ?? 0
        store.takeTheirs(id)
        XCTAssertEqual(store.notes[id]?.markdown, "again")
        XCTAssertEqual(store.notes[id]?.unsaved, false)
        XCTAssertEqual(store.revisions[id], before + 1)
        // The same words on both sides are not a question.
        MacStub.notes[id] = .init(markdown: "same", version: "m3")
        store.edit(id, "same\n")
        await store.sync(id)
        XCTAssertNil(store.conflicts[id])
        XCTAssertEqual(store.notes[id]?.unsaved, false)
    }

    func testTheMacsNotesAreKeptHere() async {
        MacStub.notes["note-7"] = .init(markdown: "# Plan\n\nThursday", version: "a")
        store.follow("mac", [row("note-7", 1)])
        await settled { self.store.notes["note-7"] != nil }
        online = false
        store = open()
        XCTAssertEqual(store.notes["note-7"]?.markdown, "# Plan\n\nThursday")
        online = true
        // Changed there: read again. Not changed: not read.
        MacStub.notes["note-7"] = .init(markdown: "# Plan\n\nFriday", version: "b")
        store.follow("mac", [row("note-7", 2)])
        await settled { self.store.notes["note-7"]?.markdown.hasSuffix("Friday") == true }
        let asked = MacStub.requests
        store.follow("mac", [row("note-7", 2)])
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(MacStub.requests, asked)
        // Closed there, then words of one's own that must not go with it.
        let mine = write("draft")
        store = { store.flush(mine); return open() }()
        store.follow("mac", [])
        XCTAssertNil(store.notes["note-7"])
        XCTAssertNotNil(store.notes[mine])
    }

    func testDeletedThereWhileChangedHere() async {
        let id = write("keep")
        await store.sync(id)
        MacStub.notes = [:]
        store.edit(id, "keep this")
        await store.sync(id)
        XCTAssertEqual(MacStub.notes[id]?.markdown, "keep this")
    }

    func testBlankNotesAreNotKept() async {
        let id = store.create(folder: nil, projectID: "none", project: nil, gateway: nil).id
        await store.sync(id)
        XCTAssertTrue(MacStub.notes.isEmpty)
        store.left(id)
        XCTAssertNil(store.notes[id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testForgettingAMacKeepsOnlyWhatItNeverSaw() async {
        let sent = write("sent"), kept = write("first")
        await store.sync(sent)
        await store.sync(kept)
        store.edit(kept, "second")
        store.forget(gatewaysExcept: [])
        XCTAssertNil(store.notes[sent])
        XCTAssertEqual(store.notes[kept]?.markdown, "second")
        XCTAssertNil(store.notes[kept]?.gateway)
    }

    private func row(_ id: String, _ at: Double) -> SessionRecord {
        SessionRecord(id: id, kind: .note, cwd: "/w/harbor", projectID: "/w/harbor", title: "Plan", status: .idle, createdAt: 0, updatedAt: at, pinned: false, surface: .note, origin: .odin)
    }

    private func settled(_ done: @escaping () -> Bool) async {
        for _ in 0 ..< 200 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done())
    }
}

private final class MacStub: URLProtocol {
    struct Note { var markdown: String, version: String }
    nonisolated(unsafe) static var notes: [String: Note] = [:]
    nonisolated(unsafe) static var requests = 0
    nonisolated(unsafe) static var losesNextAnswer = false
    static func reset() { notes = [:]; requests = 0; losesNextAnswer = false }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requests += 1
        let (status, body) = answer()
        if Self.losesNextAnswer {
            Self.losesNextAnswer = false
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func answer() -> (Int, [String: Any]) {
        var body: [String: Any] = [:]
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[0 ..< count]) }
            body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
        let parts = request.url!.pathComponents
        if parts.last == "spawn" {
            let id = "note-" + (body["id"] as! String)
            if Self.notes[id] == nil { Self.notes[id] = Note(markdown: body["markdown"] as! String, version: UUID().uuidString) }
            return (200, ["id": id, "kind": ["agent": ["id": "note"]], "cwd": "/w/harbor", "projectID": "/w/harbor", "title": "t",
                          "status": ["idle": [String: Any]()], "createdAt": 1, "updatedAt": 1, "pinned": false])
        }
        let id = parts[3]
        guard let note = Self.notes[id] else { return (404, ["error": "the note was deleted"]) }
        func whole() -> [String: Any] { ["noteId": id, "title": "", "markdown": note.markdown, "version": note.version] }
        guard request.httpMethod == "PUT" else { return (200, whole()) }
        guard body["version"] as? String == note.version else { return (409, whole()) }
        let next = Note(markdown: body["markdown"] as! String, version: UUID().uuidString)
        Self.notes[id] = next
        return (200, ["version": next.version])
    }
}
