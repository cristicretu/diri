@testable import DiriPhone
import XCTest

/// The sidebar's rows, against what `sidebar_g.odin` draws.
final class SidebarOutlineTests: XCTestCase {
    private func session(_ id: String, project: String = "/repo", updated: Double = 0, kind: String = "claudeCode", extra: [String: Any] = [:]) throws -> SessionRecord {
        var row: [String: Any] = [
            "id": id, "kind": [kind: [String: String]()], "cwd": project, "projectID": project, "title": id,
            "status": ["idle": [String: String]()], "createdAt": 0, "updatedAt": updated, "lastSeenAt": updated, "pinned": false,
        ]
        row.merge(extra) { $1 }
        return try JSONDecoder().decode(SessionRecord.self, from: JSONSerialization.data(withJSONObject: row))
    }

    private func rows(_ sessions: [SessionRecord], _ state: SidebarOutline.State = .init()) -> [SidebarOutline.Row] {
        SidebarOutline.build(sessions, projects: [:], state: state).compactMap { if case let .session(row) = $0 { row } else { nil } }
    }

    func testNewestFirstAndPinnedOnTop() throws {
        let list = try [session("old", updated: 1), session("new", updated: 3), session("pin", updated: 2, extra: ["pinned": true])]
        XCTAssertEqual(rows(list).map(\.id), ["pin", "new", "old"])
    }

    func testNestsByParentID() throws {
        // Odin gives a plain shell `parentID` alone: with `parent` it would be
        // a 1.0 workbench terminal, which has no row.
        let list = try [
            session("top", updated: 1), session("other", updated: 5),
            session("shell", updated: 9, kind: "shell", extra: ["parentID": "top"]),
            session("agent", updated: 8, extra: ["parentID": "top", "parent": "top"]),
            session("hidden", updated: 7, kind: "shell", extra: ["parent": "top"]),
        ]
        XCTAssertEqual(rows(list).map { "\($0.id) \($0.depth)" }, ["other 0", "top 0", "shell 1", "agent 1"])
    }

    func testAParentElsewhereLeavesTheRowOnTop() throws {
        let list = try [
            session("missing", updated: 3, extra: ["parentID": "gone"]),
            session("away", project: "/two", updated: 2, extra: ["parentID": "missing"]),
        ]
        XCTAssertEqual(rows(list).map(\.depth), [0, 0])
    }

    func testALoopOfParentsIsStillListed() throws {
        let list = try [session("a", updated: 2, extra: ["parentID": "b"]), session("b", updated: 1, extra: ["parentID": "a"])]
        XCTAssertEqual(Set(rows(list).map(\.id)), ["a", "b"])
    }

    func testChatsWithNoProjectComeFirstWithoutAFolder() throws {
        let list = try [
            session("in-project", updated: 9),
            session("pin", updated: 8, extra: ["pinned": true]),
            session("loose", project: "none", updated: 2),
            session("child", project: "none", updated: 7, extra: ["parentID": "loose"]),
            session("loose-new", project: "", updated: 3),
            session("loose-pin", project: "none", updated: 1, extra: ["pinned": true]),
        ]
        var state = SidebarOutline.State()
        // Closed while it still had a folder: its chats must not stay hidden.
        state.closed = ["none"]
        state.projectOrder = ["none", "/repo"]
        let named = ["none": Project(id: "none", name: "No project", root: "")]
        let items = SidebarOutline.build(list, projects: named, state: state)
        XCTAssertEqual(items.map(\.key), [
            "search", "new", "session:loose-new", "session:loose", "session:child",
            "session:pin", "session:loose-pin", "folder:/repo", "session:in-project",
        ])
        XCTAssertEqual(rows(list, state).first { $0.id == "child" }?.depth, 1)
    }

    func testEveryChatWithNoProjectIsListed() throws {
        let list = try (0 ..< 9).map { try session("s\($0)", project: "none", updated: Double($0)) }
        let items = SidebarOutline.build(list, projects: [:], state: .init())
        XCTAssertEqual(items.map(\.key), ["search", "new"] + (0 ..< 9).reversed().map { "session:s\($0)" })
    }

    func testScopeKeepsChatsWithNoProjectApart() throws {
        let list = try [session("in", updated: 1), session("loose", project: "none", updated: 2), session("empty", project: "", updated: 3)]
        var state = SidebarOutline.State()
        state.scope = "/repo"
        XCTAssertEqual(rows(list, state).map(\.id), ["in"])
        state.scope = "none"
        XCTAssertEqual(rows(list, state).map(\.id), ["empty", "loose"])
    }

    func testAPinnedChatKeepsItsHelpers() throws {
        for project in ["none", "/repo"] {
            let list = try [
                session("pin", project: project, updated: 5, extra: ["pinned": true]),
                session("helper", project: project, updated: 6, extra: ["parentID": "pin"]),
                session("its-own", project: project, updated: 7, extra: ["parentID": "helper"]),
                session("other", project: project, updated: 1),
            ]
            let shown = rows(list).map { "\($0.id) \($0.depth)" }
            let pinned = ["pin 0", "helper 1", "its-own 2"]
            XCTAssertEqual(shown, project == "none" ? ["other 0"] + pinned : pinned + ["other 0"])
        }
    }

    func testAHelperInAnotherProjectStaysThere() throws {
        let list = try [
            session("pin", updated: 5, extra: ["pinned": true]),
            session("away", project: "/two", updated: 6, extra: ["parentID": "pin"]),
        ]
        XCTAssertEqual(SidebarOutline.build(list, projects: [:], state: .init()).map(\.key), ["search", "new", "session:pin", "folder:/two", "session:away"])
    }

    func testPinnedChatsStandApartFromTheOnesWithNoProject() throws {
        let pins = try [session("a", updated: 2, extra: ["pinned": true]), session("b", updated: 1, extra: ["pinned": true])]
        XCTAssertEqual(rows(pins).map(\.startsGroup), [false, false], "nothing over them")
        let loose = try session("loose", project: "none", updated: 3)
        XCTAssertEqual(rows(pins + [loose]).map(\.startsGroup), [false, true, false])
    }

    func testOverAThousandSettledSessionsStayQuick() throws {
        let settled = try (0 ..< 1500).map { try session("d1_\($0)", project: "/p\($0 % 12)", updated: Double($0), extra: ["settled": true]) }
        let live = try (0 ..< 40).map { try session("s\($0)", project: "/p\($0 % 12)", updated: Double($0)) }
        var state = SidebarOutline.State()
        state.settledOpen = true
        let start = Date()
        let items = SidebarOutline.build(settled + live, projects: [:], state: state)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25)
        XCTAssertTrue(items.contains(.settled(count: 1500, open: true)))
        XCTAssertEqual(items.filter { if case let .session(row) = $0 { row.settled } else { false } }.count, 10)
        XCTAssertEqual(items.last, .moreSettled)
    }
}
