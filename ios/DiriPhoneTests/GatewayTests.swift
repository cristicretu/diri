import XCTest
@testable import DiriPhone

final class GatewayTests: XCTestCase {
    private final class MemoryStore: SecretStore, @unchecked Sendable {
        var items: [String: Data] = [:]
        var failWrites = false

        func read(_ account: String) -> Data? { items[account] }

        func write(_ account: String, _ data: Data?) -> Bool {
            if failWrites, data != nil { return false }
            items[account] = data
            return true
        }
    }

    private func endpoint(_ host: String, token: String = "t") -> DiriClient.Endpoint {
        .init(baseURL: URL(string: "http://\(host):7380")!, token: token)
    }

    // MARK: Keychain migration

    func testLegacySingleSlotMigratesToTheList() throws {
        let store = MemoryStore()
        store.items[GatewayStore.legacyAccount] = try JSONEncoder().encode(endpoint("100.90.0.2", token: "old"))

        let list = GatewayStore.load(from: store)

        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].endpoint.token, "old")
        XCTAssertEqual(list[0].name, "100.90.0.2")
        XCTAssertNil(store.items[GatewayStore.legacyAccount], "legacy slot removed once migrated")
        // The migrated list is what the next launch reads.
        XCTAssertEqual(GatewayStore.load(from: store), list)
    }

    func testFailedMigrationWriteKeepsTheLegacySlot() throws {
        let store = MemoryStore()
        store.failWrites = true
        store.items[GatewayStore.legacyAccount] = try JSONEncoder().encode(endpoint("mac"))

        XCTAssertEqual(GatewayStore.load(from: store).count, 1)
        XCTAssertNotNil(store.items[GatewayStore.legacyAccount], "a failed write must not unpair the phone")
    }

    /// Bytes an app from before versions left, typed out here so no change to
    /// the live types can change them.
    func testAListFromBeforeVersionsIsBroughtForward() throws {
        let store = MemoryStore()
        store.items[GatewayStore.listAccount] = Data(#"""
        [{"id":"g-1","name":"Studio","endpoint":{"baseURL":"http://100.90.0.2:7380","token":"one"}},
         {"id":"g-2","name":"forge","endpoint":{"baseURL":"http://forge:7380","token":"two"}}]
        """#.utf8)
        let expected = [Gateway(id: "g-1", name: "Studio", endpoint: endpoint("100.90.0.2", token: "one")),
                        Gateway(id: "g-2", name: "forge", endpoint: endpoint("forge", token: "two"))]

        XCTAssertEqual(GatewayStore.load(from: store), expected)

        let stored = try XCTUnwrap(store.items[GatewayStore.listAccount])
        XCTAssertEqual(try Stored.version(of: stored), 1, "written back in the new shape")
        XCTAssertEqual(GatewayStore.load(from: store), expected, "and read the same from it")
        XCTAssertNil(store.items[GatewayStore.unreadableAccount])
    }

    func testAListThatCannotBeRewrittenIsStillUsed() {
        let store = MemoryStore()
        let old = Data(#"[{"id":"g","name":"Studio","endpoint":{"baseURL":"http://mac:7380","token":"t"}}]"#.utf8)
        store.items[GatewayStore.listAccount] = old
        store.failWrites = true
        XCTAssertEqual(GatewayStore.load(from: store).map(\.name), ["Studio"])
        XCTAssertEqual(store.items[GatewayStore.listAccount], old, "the old list is untouched")
    }

    func testAListThatCannotBeReadIsPutAside() {
        for bad in [#"[{"id":"g","name":"Studio"}]"#, #"{"schemaVersion":1,"gateways":[{"id":4}]}"#, #"{"schemaVersion":1,"gat"#, #"{"schemaVersion":-1}"#] {
            let store = MemoryStore()
            store.items[GatewayStore.listAccount] = Data(bad.utf8)
            XCTAssertEqual(GatewayStore.load(from: store), [], bad)
            XCTAssertEqual(store.items[GatewayStore.unreadableAccount], Data(bad.utf8), "kept as it was")

            let paired = [Gateway(name: "Studio", endpoint: endpoint("mac"))]
            XCTAssertTrue(GatewayStore.save(paired, to: store))
            XCTAssertEqual(GatewayStore.load(from: store), paired)
            XCTAssertEqual(store.items[GatewayStore.unreadableAccount], Data(bad.utf8), "and still there after pairing again")

            GatewayStore.save([], to: store)
            XCTAssertTrue(store.items.isEmpty, "removing the last Mac leaves no token behind")
        }
    }

    func testAListFromALaterDiriIsLeftAlone() {
        let store = MemoryStore()
        let later = Data(#"{"schemaVersion":2,"macs":[]}"#.utf8)
        store.items[GatewayStore.listAccount] = later
        XCTAssertEqual(GatewayStore.load(from: store), [])
        XCTAssertEqual(store.items[GatewayStore.listAccount], later)
        XCTAssertEqual(store.items[GatewayStore.unreadableAccount], later)
    }

    func testListWinsOverLegacyAndEmptyStoreIsEmpty() throws {
        let store = MemoryStore()
        XCTAssertEqual(GatewayStore.load(from: store), [])
        let saved = [Gateway(name: "Mac", endpoint: endpoint("mac")), Gateway(name: "forge", endpoint: endpoint("forge"))]
        XCTAssertTrue(GatewayStore.save(saved, to: store))
        store.items[GatewayStore.legacyAccount] = try JSONEncoder().encode(endpoint("stale"))
        XCTAssertEqual(GatewayStore.load(from: store), saved)
        XCTAssertTrue(GatewayStore.save([], to: store))
        XCTAssertNil(store.items[GatewayStore.listAccount])
    }

    func testRepairingTheSameAddressKeepsPriority() {
        let mac = Gateway(name: "Mac", endpoint: endpoint("mac", token: "a"))
        let forge = Gateway(name: "forge", endpoint: endpoint("forge"))
        let list = GatewayStore.adding(Gateway(name: "Mac", endpoint: endpoint("mac", token: "b")), to: [mac, forge])
        XCTAssertEqual(list.map(\.id), [mac.id, forge.id])
        XCTAssertEqual(list[0].endpoint.token, "b")
        XCTAssertEqual(GatewayStore.adding(Gateway(name: "pi", endpoint: endpoint("pi")), to: list).map(\.name),
                       ["Mac", "forge", "pi"])
    }

    // MARK: Selection + failover

    func testHighestPriorityReachableIsLive() {
        let mac = Gateway(name: "Mac", endpoint: endpoint("mac"))
        let forge = Gateway(name: "forge", endpoint: endpoint("forge"))
        let list = [mac, forge]
        XCTAssertEqual(GatewayProbe.live(list, outcomes: [mac.id: .reachable(host: "Mac"), forge.id: .reachable(host: "forge")]), mac)
        XCTAssertEqual(GatewayProbe.live(list, outcomes: [mac.id: .unreachable("down"), forge.id: .reachable(host: "forge")]), forge)
        XCTAssertEqual(GatewayProbe.live(list, outcomes: [mac.id: .unauthorized, forge.id: .reachable(host: "forge")]), forge)
        XCTAssertNil(GatewayProbe.live(list, outcomes: [mac.id: .unreachable("x")]))
    }

    func testProbesRunConcurrentlyAndASilentHostTimesOut() async {
        let mac = Gateway(name: "Mac", endpoint: endpoint("mac"))
        let forge = Gateway(name: "forge", endpoint: endpoint("forge"))
        let started = ContinuousClock.now
        let outcomes = await GatewayProbe.probeAll([mac, forge], timeout: .milliseconds(300)) { gateway in
            if gateway.name == "Mac" {
                // A Mac asleep with its lid closed: never answers.
                try? await Task.sleep(for: .seconds(30))
                return .reachable(host: "Mac")
            }
            try? await Task.sleep(for: .milliseconds(50))
            return .reachable(host: "forge")
        }
        let elapsed = ContinuousClock.now - started
        XCTAssertEqual(outcomes[forge.id], .reachable(host: "forge"))
        guard case .unreachable = outcomes[mac.id] else { return XCTFail("silent Mac must time out") }
        XCTAssertLessThan(elapsed, .seconds(2), "one silent host must not stall the probe")
        XCTAssertEqual(GatewayProbe.live([mac, forge], outcomes: outcomes), forge)
    }

    func testFailsBackWhenThePreferredHostReturns() async {
        let mac = Gateway(name: "Mac", endpoint: endpoint("mac"))
        let forge = Gateway(name: "forge", endpoint: endpoint("forge"))
        let up = await GatewayProbe.probeAll([mac, forge], timeout: .seconds(1)) { .reachable(host: $0.name) }
        XCTAssertEqual(GatewayProbe.live([mac, forge], outcomes: up), mac)
    }

    // MARK: Merged list

    @MainActor
    func testMergeTagsByGatewayOnlyWhenSeveralContribute() {
        func record(_ id: String) -> SessionRecord {
            SessionRecord(id: id, kind: .claudeCode, foregroundAgent: nil, cwd: "/r", projectID: "p",
                          worktreePath: nil, gitBranch: nil, title: id, status: .idle, needsInput: nil,
                          parent: nil, createdAt: 1, updatedAt: 1, lastSeenAt: nil, pinned: false,
                          archivedAt: nil, host: nil, hibernation: nil, surface: .chat, origin: .odin)
        }
        let mac = Gateway(name: "Mac", endpoint: endpoint("mac"))
        let forge = Gateway(name: "forge", endpoint: endpoint("forge"))
        let macList = DiriClient.SessionsResponse(host: "Mac", sessions: [record("a"), record("dup")], projects: nil)
        let forgeList = DiriClient.SessionsResponse(host: "forge", sessions: [record("b"), record("dup")], projects: nil)

        let single = AppModel.merge([(mac, macList)])
        XCTAssertEqual(single.sessions.map(\.gateway), [nil, nil])

        let merged = AppModel.merge([(mac, macList), (forge, forgeList)])
        XCTAssertEqual(merged.sessions.map(\.id), ["a", "dup", "b"])
        XCTAssertEqual(merged.sessions.map(\.gateway), ["Mac", "Mac", "forge"])
        XCTAssertEqual(merged.owner["b"], forge.id)
        XCTAssertEqual(merged.owner["dup"], mac.id, "a duplicate id belongs to the higher-priority gateway")
    }
}
