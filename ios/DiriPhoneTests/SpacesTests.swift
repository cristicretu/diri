@testable import DiriPhone
import UIKit
import XCTest

/// The Mac's spaces on the phone: what is read, which one is open, and what a
/// change shows before the Mac has made it.
@MainActor
final class SpacesTests: XCTestCase {
    private var models: [AppModel] = []

    override func setUp() {
        super.setUp()
        FakeMac.reset()
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            models.forEach { $0.setActive(false) }
            models = []
        }
        FakeMac.reset()
        super.tearDown()
    }

    private func space(_ id: String, _ projects: [String] = [], light: Palette? = nil, dark: Palette? = nil) -> Space {
        Space(id: id, name: id, color: "gray", light: light, dark: dark, projects: projects)
    }

    private func session(_ id: String, _ project: String, updated: Double = 2, extra: [String: Any] = [:]) -> [String: Any] {
        [
            "id": id, "kind": ["claudeCode": [String: String]()], "cwd": project, "projectID": project, "title": id,
            "status": ["idle": [String: String]()], "createdAt": 1, "updatedAt": updated, "lastSeenAt": updated, "pinned": false, "surface": "chat",
        ].merging(extra) { $1 }
    }

    private func record(_ id: String, _ project: String, updated: Double = 2, extra: [String: Any] = [:]) throws -> SessionRecord {
        try JSONDecoder().decode(SessionRecord.self, from: JSONSerialization.data(withJSONObject: session(id, project, updated: updated, extra: extra)))
    }

    private func until(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    // MARK: - Reading

    func testAnUnreadableSpaceIsLeftOutAndAMacWithoutAnyHasNone() throws {
        func spaces(_ json: String) throws -> [Space]? {
            try JSONDecoder().decode(DiriClient.SessionsResponse.self, from: Data(json.utf8)).spaces
        }
        let read = try spaces(#"""
        {"host":"Studio","sessions":[],"spaces":[
         {"id":"a","name":"Work","color":"blue","icon":"briefcase","look":"theme:nord","light":{"page":"ECEFF4FF","new_ink":"000000FF","text":"oops"},"projects":["p"],"later":1},
         {"name":"no id"},{"id":"b","name":"Home","color":"gray","projects":[]}]}
        """#)
        XCTAssertEqual(read?.map(\.id), ["a", "b"])
        XCTAssertNotNil(read?[0].light?[.page])
        XCTAssertNil(read?[0].light?[.text])
        XCTAssertEqual(try spaces(#"{"host":"Studio","sessions":[]}"#) ?? [], [])
    }

    func testAPaletteIsKeptExactly() throws {
        let words = ["page": "FAF4EDFF", "border": "0102037F", "on_primary": "00000000", "str": "89ABCDEF"]
        let palette = try JSONDecoder().decode(Palette.self, from: JSONEncoder().encode(words))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(palette)), words)
    }

    func testColoursFollowTheLookWhereItIsWorn() {
        let look = Palette([.page: 0x102030FF])
        let color = Palette.Ink.page.color(.white, .black), other = Palette.Ink.text.color(.white, .black)
        func worn(_ style: UIUserInterfaceStyle, _ colors: SpaceColors?) -> UITraitCollection {
            UITraitCollection { $0.userInterfaceStyle = style; $0[SpaceColorsTrait.self] = colors }
        }
        let light = SpaceColors(light: look, dark: nil)
        XCTAssertEqual(color.resolvedColor(with: worn(.light, light)), look[.page])
        XCTAssertEqual(color.resolvedColor(with: worn(.dark, light)), .black)
        XCTAssertEqual(color.resolvedColor(with: worn(.light, nil)), .white)
        XCTAssertEqual(other.resolvedColor(with: worn(.light, light)), .white, "an ink the look has not is the phone's own")
    }

    func testALookWithOneSideIsThatAtAnyTime() {
        let palette = Palette([.page: 0xFFFFFFFF])
        XCTAssertEqual(SpaceColors(light: palette, dark: nil)?.style, .light)
        XCTAssertEqual(SpaceColors(light: nil, dark: palette)?.style, .dark)
        XCTAssertEqual(SpaceColors(light: palette, dark: palette)?.style, .unspecified)
        XCTAssertNil(SpaceColors(light: nil, dark: nil))
    }

    func testAgentIdentityAcrossCreationAndMerge() throws {
        let spaces = Spaces(defaults: nil)
        spaces.take([], heard: true)
        XCTAssertEqual(spaces.implicit.name, "Diri")
        XCTAssertEqual(spaces.implicit.icon, "diri")
        XCTAssertNotNil(UIImage(named: "favicon-96"))
        let old = Space(id: "12345678", name: "Personal", color: "gray", icon: "rocket", projects: [])
        spaces.take([.diri, old], heard: true)
        XCTAssertEqual(spaces.open, .diri)
        spaces.enter(old.id)
        XCTAssertEqual(spaces.open, old)
        let done = spaces.expect { $0.removeAll { $0.id == Space.diri.id } }
        XCTAssertFalse(spaces.isOn)
        XCTAssertEqual(spaces.implicit, old)
        done(true)
        let json = #"{"host":"Studio","sessions":[],"implicitSpace":{"id":"12345678","name":"Personal","color":"gray","icon":"rocket","projects":[]}}"#
        let payload = try JSONDecoder().decode(DiriClient.SessionsResponse.self, from: Data(json.utf8))
        let restarted = Spaces(defaults: nil)
        restarted.take(payload.spaces ?? [], heard: true, implicit: payload.implicitSpace)
        XCTAssertFalse(restarted.isOn)
        XCTAssertEqual(restarted.implicit, old)
    }

    // MARK: - Which space

    func testDirectChatsUseSpaceIdentityWithoutAProject() throws {
        let homes = SpaceHomes([space("a"), space("b")], open: 1)
        let chat = try record("chat", "", extra: ["spaceID": "b"])
        let child = try record("child", "", extra: ["parentID": "chat"])
        let ordinary = try record("other", "")
        XCTAssertEqual(homes.places(of: [chat, child, ordinary]), [1, 1, 0])
        XCTAssertEqual(homes.places(of: [chat, ordinary]), [1, 0])
    }

    func testSpaceAgentHasOneSlotAboveLooseAndPinnedSessions() throws {
        let homes = SpaceHomes([space("a", ["one"]), space("b", ["two"])], open: 0)
        let state = SidebarOutline.State(homes: homes, spaceChatTitle: "Personal")
        func keys(_ list: [SessionRecord]) -> [String] {
            SidebarOutline.build(list, projects: [:], state: state).map(\.key)
        }
        XCTAssertEqual(keys([]), ["search", "new", "space-chat"])
        let rows = try [
            record("a-chat", "", extra: ["spaceID": "a"]),
            record("b-chat", "", extra: ["spaceID": "b"]),
            record("pin", "one", extra: ["pinned": true]),
            record("free", ""), record("work", "one")
        ]
        XCTAssertEqual(keys(rows), ["search", "new", "session:a-chat", "session:free", "session:pin", "folder:one", "session:work"])
        XCTAssertEqual(SidebarOutline.build([], projects: [:], state: .init()).map(\.key), ["search", "new"])
    }

    func testASessionIsWhereTheOneThatStartedItIs() throws {
        let homes = SpaceHomes([space("a", ["one"]), space("b", ["two"])], open: 0)
        let list = try [
            record("top", "two"), record("child", "one", extra: ["parentID": "top"]), record("grandchild", "one", extra: ["parent": "child"]),
            record("orphan", "two", extra: ["parentID": "gone"]), record("nowhere", "three"),
            record("x", "two", extra: ["parentID": "y"]), record("y", "one", extra: ["parentID": "x"]),
        ]
        XCTAssertEqual(homes.places(of: list), [1, 1, 1, 1, 0, 1, 0])
    }

    func testTheSidebarListsTheOpenSpaceAndTheOthersCall() throws {
        let homes = SpaceHomes([space("a", ["one"]), space("b", ["two"]), space("c", ["three"]), space("d", ["four"])], open: 1)
        let asks: [String: Any] = ["status": ["needsInput": ["_0": "question"]]], unseen: [String: Any] = ["lastSeenAt": 0]
        let list = try [
            record("asks", "one", extra: asks), record("done", "one", extra: unseen),
            record("here", "two", extra: asks), record("closed-here", "two", extra: ["settled": true]),
            record("ready", "three", extra: unseen),
            record("busy", "four", extra: ["status": ["working": [String: String]()]]), record("closed", "four", extra: asks.merging(["settled": true]) { $1 }),
        ]
        let items = SidebarOutline.build(list, projects: [:], state: .init(homes: homes))
        XCTAssertEqual(items.compactMap { if case let .session(row) = $0 { row.id } else { nil } }, ["here"])
        XCTAssertTrue(items.contains(.settled(count: 1, open: false)), "only this space's closed chats are counted")
        XCTAssertEqual(SidebarOutline.calls(list, homes: homes), [0: .needsYou, 2: .finished])
    }

    // MARK: - Open and changed

    func testTheOpenSpaceFollowsTheSessionOnlyWhenItChanges() throws {
        let spaces = Spaces(defaults: nil)
        XCTAssertFalse(spaces.isOn)
        spaces.take([space("a", ["one"])], heard: true)
        XCTAssertFalse(spaces.isOn, "one space is none")
        spaces.take([space("a", ["one"]), space("b", ["two"])], heard: true)
        XCTAssertEqual(spaces.open?.id, "a")

        let two = try record("s", "two")
        spaces.follow(two) { _ in nil }
        XCTAssertEqual(spaces.open?.id, "b")
        XCTAssertEqual(spaces.lastSession(in: "b"), "s")
        spaces.enter("a")
        spaces.follow(two) { _ in nil }
        XCTAssertEqual(spaces.open?.id, "a", "the same session pulled its space back")

        spaces.take([], heard: false)
        XCTAssertTrue(spaces.isOn, "a Mac that is away took the spaces with it")
        spaces.enter("b")
        spaces.take([space("a", ["one"]), space("c", ["two"])], heard: true)
        XCTAssertEqual(spaces.open?.id, "a", "the open one is gone")
        spaces.take([], heard: true)
        XCTAssertNil(spaces.open)
        XCTAssertNil(spaces.homes)
    }

    func testAChangeShowsAtOnceAndStaysUntilTheMacHasIt() {
        let spaces = Spaces(defaults: nil), before = [space("a"), space("b")]
        var after = before
        after[0].name = "Work"
        spaces.take(before, heard: true)
        let done = spaces.expect { $0[0].name = "Work" }
        XCTAssertEqual(spaces.list, after)
        done(true)
        spaces.take(before, heard: true)
        XCTAssertEqual(spaces.list, after, "an older list took the change back")
        spaces.take(after, heard: true)
        after[0].name = "Studio"
        spaces.take(after, heard: true)
        XCTAssertEqual(spaces.list[0].name, "Studio", "the Mac's later name lost to ours")

        let refused = spaces.expect { $0[0].name = "Never" }
        refused(false)
        XCTAssertEqual(spaces.list, after)
    }

    func testARestartOpensWhereItWasLeftInItsColours() throws {
        let name = "spaces-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let look = Palette([.page: 0x102030FF])
        let first = Spaces(defaults: defaults)
        first.take([space("a"), space("b", ["two"], light: look)], heard: true)
        try first.follow(record("s", "two")) { _ in nil }

        let second = Spaces(defaults: defaults)
        XCTAssertFalse(second.isOn)
        XCTAssertEqual(second.colors, SpaceColors(light: look, dark: nil), "the app starts in other colours")
        second.take([space("a"), space("b", ["two"], light: look)], heard: true)
        XCTAssertEqual(second.open?.id, "b")
        XCTAssertEqual(second.lastSession(in: "b"), "s")
        second.enter("a")
        XCTAssertNil(second.colors)
        second.take([space("a"), space("b")], heard: true)
        XCTAssertNil(Spaces(defaults: defaults).colors)
    }

    // MARK: - With a Mac

    /// A Mac with these sessions, whose spaces are `spaces`.
    private func answer(_ sessions: [[String: Any]], spaces: [Space]) throws {
        let projects = ["one", "two", "three"].map { ["id": $0, "name": $0, "root": $0] }
        let list = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spaces))
        let body = try JSONSerialization.data(withJSONObject: ["host": "Studio", "sessions": sessions, "projects": projects, "spaces": list])
        FakeMac.answer("/api/sessions", with: String(decoding: body, as: UTF8.self))
    }

    private func model() async throws -> AppModel {
        FakeMac.features = ["messages", "spaces"]
        let store = MemoryStore()
        GatewayStore.save([Gateway(id: "g", name: "Studio", endpoint: FakeMac.endpoint)], to: store)
        let model = AppModel(store: store, transport: FakeMac.configuration())
        model.backstopInterval = .seconds(60)
        models.append(model)
        model.setActive(true)
        try await until("the spaces") { model.spaces.isOn && model.takesSpaces }
        return model
    }

    func testASpaceOpensWithWhatItWasLeftWith() async throws {
        try answer([
            session("a1", "one"), session("b-new", "two", updated: 9), session("b-old", "two", updated: 3),
            session("b-closed", "two", updated: 20, extra: ["settled": true]),
        ], spaces: [space("a", ["one"]), space("b", ["two"]), space("c", ["three"])])
        let model = try await model()
        XCTAssertNil(model.enter(space: "a"), "it is open already")
        XCTAssertEqual(model.enter(space: "b"), .session("b-new"), "never opened: its newest")
        model.selectedSessionID = "b-old"
        model.selectedSessionID = "a1"
        XCTAssertEqual(model.spaces.open?.id, "a")
        XCTAssertEqual(model.enter(space: "b"), .session("b-old"))
        XCTAssertEqual(model.enter(space: "c"), .new(project: "three"), "nothing there: a new one in its project")
        XCTAssertEqual(model.projects(in: "b"), ["two"])
    }

    func testARefusedChangeIsTakenBackAndSaid() async throws {
        try answer([session("a1", "one")], spaces: [space("a", ["one"]), space("b", ["two"])])
        let model = try await model()
        FakeMac.on("/api/spaces") { _, _ in (409, #"{"error":"That space isn’t on your Mac any more."}"#) }
        do {
            try await model.rename(space: "b", "Work")
            XCTFail("nothing was said")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("any more"), error.localizedDescription)
        }
        XCTAssertEqual(model.spaces["b"]?.name, "b")
    }

    func testWhatTheMacIsAskedFor() async throws {
        try answer([session("a1", "one")], spaces: [space("a", ["one"]), space("b", ["two"]), space("c", ["three"])])
        let model = try await model()
        FakeMac.answer("/api/spaces", with: #"{"ok":true,"id":"b"}"#)
        try await model.setIcon(nil, space: "b")
        try await model.move(project: "one", to: "c")
        XCTAssertEqual(model.spaces.list.map(\.projects), [[], ["two"], ["three", "one"]])
        try await model.move(space: "c", to: 0)
        XCTAssertEqual(model.spaces.list.map(\.id), ["c", "a", "b"])
        try await model.merge(space: "b")
        XCTAssertEqual(model.spaces.list.map(\.projects), [["three", "one"], ["two"]], "its projects go to the space beside it")
        XCTAssertEqual(FakeMac.bodies("/api/spaces").map { $0["do"] as? String }, ["edit", "move", "place", "merge"])
        XCTAssertEqual(FakeMac.bodies("/api/spaces").first?["icon"] as? String, "")
    }

    func testTheSpaceBesideOne() {
        let list = [space("a"), space("b"), space("c")]
        XCTAssertEqual(AppModel.beside("a", in: list)?.id, "b")
        XCTAssertEqual(AppModel.beside("c", in: list)?.id, "b")
        XCTAssertNil(AppModel.beside("a", in: [space("a")]))
    }
}
