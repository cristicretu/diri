@testable import DiriPhone
import XCTest

/// Commit, push and pull requests: what the Mac says is possible, and asking for each thing once.
final class ShipTests: XCTestCase {
    private var client: DiriClient!

    override func setUp() {
        super.setUp()
        ShipMac.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ShipMac.self]
        client = DiriClient(endpoint: .init(baseURL: URL(string: "http://ship-mac:7380")!, token: "t"), configuration: configuration)
    }

    override func tearDown() {
        ShipMac.reset()
        client = nil
        super.tearDown()
    }

    // MARK: - The row's mark

    private func session(updated: Double = 1, seen: Double = 1, pr: Any? = nil) throws -> SessionRecord {
        var row: [String: Any] = [
            "id": "s", "kind": ["claudeCode": [String: String]()], "cwd": "/repo", "projectID": "/repo", "title": "s",
            "status": ["idle": [String: String]()], "createdAt": 0, "updatedAt": updated, "lastSeenAt": seen, "pinned": false,
        ]
        row["pr"] = pr
        return try JSONDecoder().decode(SessionRecord.self, from: JSONSerialization.data(withJSONObject: row))
    }

    private func trailing(_ session: SessionRecord) -> SidebarOutline.Row.Trailing? {
        SidebarOutline.build([session], projects: [:], state: .init()).compactMap { if case let .session(row) = $0 { row.trailing } else { nil } }.first
    }

    private func mark(_ state: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["number": 41, "state": state, "url": "https://github.com/acme/harbor/pull/41"].merging(more) { $1 }
    }

    func testARowCarriesItsPullRequest() throws {
        let pr = try XCTUnwrap(session(pr: mark("open", ["checks": "failing", "review": "changes_requested"])).pr)
        XCTAssertEqual(pr.number, 41)
        XCTAssertEqual(pr.checks, .failing)
        XCTAssertEqual(pr.review, .changesRequested)
        XCTAssertEqual(pr.spoken, "PR #41, Checks failing, Changes requested")
    }

    /// A newer Mac may say something this app has no word for. The chat must still be listed.
    func testAnUnknownMarkLeavesTheRow() throws {
        XCTAssertNil(try session(pr: mark("queued")).pr)
        XCTAssertNil(try session(pr: "41").pr)
        XCTAssertNil(try session().pr)
    }

    func testTheMarksWords() throws {
        XCTAssertEqual(try session(pr: mark("open")).pr?.spoken, "PR #41, Open")
        XCTAssertEqual(try session(pr: mark("draft")).pr?.spoken, "PR #41, Draft")
        XCTAssertEqual(try session(pr: mark("merged", ["checks": "passing"])).pr?.spoken, "PR #41, Merged")
        XCTAssertEqual(try session(pr: mark("closed", ["checks": "failing"])).pr?.spoken, "PR #41, Closed")
        XCTAssertEqual(try session(pr: mark("open", ["checks": "pending", "review": "approved"])).pr?.spoken, "PR #41, Checks running, Approved")
    }

    func testTheMarkGivesWayToNewsAndAClosedOneToTheAge() throws {
        let open = try session(pr: mark("open"))
        XCTAssertEqual(trailing(open), open.pr.map { .pull($0) })
        let merged = try session(pr: mark("merged"))
        XCTAssertEqual(trailing(merged), merged.pr.map { .pull($0) })
        guard case .age = trailing(try session(pr: mark("closed"))) else { return XCTFail("a closed one is over") }
        guard case .age = trailing(try session()) else { return XCTFail("no pull request, no mark") }
        XCTAssertEqual(trailing(try session(updated: 9, seen: 1, pr: mark("open"))), .unread)
    }

    // MARK: - What the branch allows

    private static func git(_ more: String = "", actions: String = #""commit""#, forge: String = "github", staged: Int = 0, ahead: Int = 0, isDefault: Bool = false) -> String {
        #"{"branch":"feat/retry","head":"h1","upstream":"","defaultBranch":"main","forge":"\#(forge)","detached":false,"isDefault":\#(isDefault),"remote":true,"dirty":2,"staged":\#(staged),"ahead":\#(ahead),"actions":[\#(actions)]\#(more)}"#
    }

    private func state(_ json: String) throws -> GitState { try JSONDecoder().decode(GitState.self, from: Data(json.utf8)) }

    @MainActor
    func testOnlyWhatTheMacOffers() throws {
        let clean = try state(Self.git(actions: ""))
        XCTAssertFalse(ShipBar.shows(clean))
        let odd = try state(Self.git(actions: #""commit","cherryPick""#))
        XCTAssertTrue(odd.can(.commit))
        XCTAssertFalse(odd.can(.push))
        XCTAssertTrue(ShipBar.shows(odd))
        XCTAssertFalse(ShipBar.shows(try state(Self.git(actions: #""cherryPick""#))))
    }

    func testTheMacsWords() throws {
        XCTAssertEqual(try state(Self.git()).commitTitle, "Commit")
        XCTAssertEqual(try state(Self.git(staged: 3)).commitTitle, "Commit 3 staged")
        XCTAssertEqual(try state(Self.git()).pushTitle, "Push")
        XCTAssertEqual(try state(Self.git(ahead: 2)).pushTitle, "Push ↑2")
        let hub = try state(Self.git()), lab = try state(Self.git(forge: "gitlab"))
        XCTAssertEqual([hub.short, hub.long, hub.name(4)], ["PR", "pull request", "PR #4"])
        XCTAssertEqual([lab.short, lab.long, lab.name(4)], ["MR", "merge request", "MR !4"])
    }

    @MainActor
    func testOnlyGitHubsOwnHaveAPage() {
        XCTAssertTrue(PullRequestView.shows("https://github.com/acme/harbor/pull/41"))
        XCTAssertFalse(PullRequestView.shows("https://github.example.com/acme/harbor/pull/41"))
        XCTAssertFalse(PullRequestView.shows("https://gitlab.com/acme/harbor/-/merge_requests/4"))
        XCTAssertFalse(PullRequestView.shows("http://github.com/acme/harbor/pull/41"))
    }

    // MARK: - Asking once

    func testACommitNamesWhatWasOnTheScreen() async throws {
        let state = try state(Self.git(staged: 1))
        ShipMac.answer("git/commit", #"{"ok":true}"#)
        try await client.commit("Say it", push: true, toDefault: false, state: state, id: "id-1", sessionID: "s_a")
        let sent = try XCTUnwrap(ShipMac.bodies("git/commit").first)
        XCTAssertEqual(sent["id"] as? String, "id-1")
        XCTAssertEqual(sent["branch"] as? String, "feat/retry")
        XCTAssertEqual(sent["head"] as? String, "h1")
        XCTAssertEqual(sent["staged"] as? Bool, true)
        XCTAssertEqual(sent["message"] as? String, "Say it")
        XCTAssertEqual(sent["push"] as? Bool, true)
        XCTAssertEqual(sent["toDefault"] as? Bool, false)
    }

    /// The Mac may have done it before the link dropped: the second try has to say it is the same one.
    func testADroppedLinkIsTriedAgainAsTheSameThing() async throws {
        ShipMac.drop("git/push")
        ShipMac.answer("git/push", #"{"ok":true,"once":true}"#)
        try await client.push(toDefault: false, state: state(Self.git()), id: "id-2", sessionID: "s_a")
        XCTAssertEqual(ShipMac.bodies("git/push").compactMap { $0["id"] as? String }, ["id-2", "id-2"])
    }

    func testARefusalIsNotTriedAgain() async throws {
        ShipMac.answer("git/push", #"{"error":"The remote refused the push"}"#, status: 409)
        do {
            try await client.push(toDefault: false, state: state(Self.git()), id: "id-3", sessionID: "s_a")
            XCTFail("it was refused")
        } catch {
            XCTAssertEqual(ShipProblem(error).message, "The remote refused the push")
        }
        XCTAssertEqual(ShipMac.bodies("git/push").count, 1)
    }

    /// A tap after a failure is the same wish; one after it worked is a new one.
    @MainActor
    func testATapAfterAFailureKeepsItsId() async throws {
        ShipMac.answer("git", Self.git(actions: #""push""#))
        let store = ShipStore(sessionID: "s_a", client: client)
        await store.load()
        ShipMac.answer("git/push", #"{"error":"The Mac can't reach the remote"}"#, status: 409)
        let first = await store.push()
        XCTAssertFalse(first)
        XCTAssertEqual(store.problem?.message, "The Mac can't reach the remote")
        ShipMac.answer("git/push", #"{"ok":true}"#)
        let second = await store.push()
        XCTAssertTrue(second)
        XCTAssertNil(store.problem)
        let third = await store.push()
        XCTAssertTrue(third)
        let ids = ShipMac.bodies("git/push").compactMap { $0["id"] as? String }
        XCTAssertEqual(ids.count, 3)
        guard ids.count == 3 else { return }
        XCTAssertEqual(ids[0], ids[1])
        XCTAssertNotEqual(ids[1], ids[2])
    }

    @MainActor
    func testTwoTapsAreOneCommit() async throws {
        ShipMac.answer("git", Self.git())
        let store = ShipStore(sessionID: "s_a", client: client)
        await store.load()
        ShipMac.answer("git/commit", #"{"ok":true}"#)
        async let one = store.commit("Say it", push: false)
        async let two = store.commit("Say it", push: false)
        let done = await [one, two]
        XCTAssertEqual(done.filter { $0 }.count, 1)
        XCTAssertEqual(ShipMac.bodies("git/commit").count, 1)
    }

    func testOnceIDs() {
        var ids = OnceIDs()
        let first = ids.id(for: "h1 push")
        XCTAssertEqual(ids.id(for: "h1 push"), first)
        XCTAssertNotEqual(ids.id(for: "h2 push"), first)
        ids.done("h1 push")
        XCTAssertNotEqual(ids.id(for: "h1 push"), first)
    }

    func testWhatWentWrong() {
        let body = #"{"error":"The pre-commit hook failed","detail":"lint: 1 error","stale":false,"committed":false}"#
        XCTAssertEqual(ShipProblem(DiriClient.Failure.conflict(Data(body.utf8))), ShipProblem(message: "The pre-commit hook failed", detail: "lint: 1 error"))
        let half = #"{"error":"The Mac can't reach the remote","committed":true}"#
        XCTAssertTrue(ShipProblem(DiriClient.Failure.conflict(Data(half.utf8))).committed)
        XCTAssertTrue(ShipProblem(DiriClient.Failure.conflict(Data(#"{"error":"x","stale":true}"#.utf8))).stale)
        XCTAssertEqual(ShipProblem(DiriClient.Failure.daemonUnreachable("lost")).message, "Your Mac didn’t answer. Try again: nothing is done twice.")
        XCTAssertEqual(ShipProblem(DiriClient.Failure.http(400, "No message")).message, "No message")
    }

    // MARK: - The pull request

    private static func pull(_ changed: [String: Any] = [:]) throws -> PullRequest {
        let run: (String, String) -> [String: Any] = { ["name": $0, "workflow": "CI", "state": $1, "url": ""] }
        let page: [String: Any] = [
            "number": 41, "url": "https://github.com/acme/harbor/pull/41", "title": "Give up after five seconds", "state": "open", "body": "", "author": "mira",
            "head": "fix/timeout", "headOid": "abc", "base": "main", "mergeable": "mergeable", "mergeState": "unstable", "additions": 1, "deletions": 0,
            "canMerge": true, "canReview": true, "approved": false, "methods": ["squash", "merge"], "checks": [run("lint", "failed"), run("build", "running")], "reviews": [[String: Any]](),
        ]
        return try JSONDecoder().decode(PullRequest.self, from: JSONSerialization.data(withJSONObject: page.merging(changed) { $1 }))
    }

    func testWhyThereIsNoMergeButton() throws {
        XCTAssertNil(try Self.pull().blocked)
        XCTAssertEqual(try Self.pull(["state": "draft"]).blocked, "This is a draft")
        XCTAssertEqual(try Self.pull(["canMerge": false]).blocked, "You can’t merge in this repository")
        XCTAssertEqual(try Self.pull(["mergeable": "conflicting"]).blocked, "Conflicts with main")
        XCTAssertEqual(try Self.pull(["mergeState": "behind"]).blocked, "Behind main. Update the branch first.")
        XCTAssertEqual(try Self.pull(["mergeState": "blocked"]).blocked, "A required check or review is missing")
        XCTAssertEqual(try Self.pull(["methods": ["fastForward"]]).blocked, "This repository allows no way to merge")
    }

    @MainActor
    func testMergingNamesThePullRequestAndTheBranch() throws {
        let pull = try Self.pull()
        XCTAssertEqual(pull.ways, [.squash, .merge])
        XCTAssertEqual(PullRequestView.question((pull, .squash)), "Squash and merge #41 into main?")
        XCTAssertEqual(PullRequestView.caution(pull), "Give up after five seconds\n1 check is failing.\n1 check is still running.")
        XCTAssertEqual(PullRequestView.caution(try Self.pull(["checks": [[String: Any]]()])), "Give up after five seconds")
    }

    /// The Mac merges that commit into that branch, or nothing.
    func testAMergeNamesTheCommitThatWasRead() async throws {
        ShipMac.answer("pr/merge", #"{"ok":true,"queued":true}"#)
        let queued = try await client.merge(Self.pull(), method: .squash, id: "id-4", sessionID: "s_a")
        XCTAssertTrue(queued)
        let sent = try XCTUnwrap(ShipMac.bodies("pr/merge").first)
        XCTAssertEqual(sent["head"] as? String, "abc")
        XCTAssertEqual(sent["base"] as? String, "main")
        XCTAssertEqual(sent["method"] as? String, "squash")
        XCTAssertEqual(sent["url"] as? String, "https://github.com/acme/harbor/pull/41")
    }

    @MainActor
    func testChecksThatAreDone() throws {
        let all = try Self.pull(["checks": ["passed", "skipped", "passed"].map { ["name": "a", "workflow": "", "state": $0, "url": ""] }]).checks
        XCTAssertEqual(PullRequestView.settled(all), "2 passed, 1 skipped")
        XCTAssertEqual(PullRequestView.settled([all[0]]), "1 passed")
        XCTAssertEqual(PullRequestView.settled([all[1]]), "1 skipped")
    }

    func testWhereAThreadIs() throws {
        func place(_ line: Int, _ start: Int) throws -> String {
            let json = #"{"id":"t","path":"src/net/client.ts","line":\#(line),"startLine":\#(start),"outdated":false,"resolved":false,"hunk":"","prompt":"","comments":[]}"#
            return try JSONDecoder().decode(ReviewThread.self, from: Data(json.utf8)).place
        }
        XCTAssertEqual(try place(12, 0), "client.ts:12")
        XCTAssertEqual(try place(12, 9), "client.ts:9–12")
        XCTAssertEqual(try place(12, 12), "client.ts:12")
        XCTAssertEqual(try place(0, 0), "client.ts")
    }

    func testAPullRequestsTextLosesItsHTMLOnly() {
        XCTAssertEqual(PullText.clean("<!-- say what\nchanged -->\r\nFixes a hang.<br/>Really."), "Fixes a hang.\nReally.")
        XCTAssertEqual(PullText.clean("<details><summary>More</summary>\nText\n</details>"), "More\nText")
        XCTAssertEqual(PullText.clean("```html\n<p>kept</p>\n```"), "```html\n<p>kept</p>\n```")
        XCTAssertEqual(PullText.clean("a < b and Array<Int>"), "a < b and Array<Int>")
    }
}

/// Answers by the part of the path after the session; the last answer given for one stays.
private final class ShipMac: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [String: [(status: Int, body: String)]] = [:]
    nonisolated(unsafe) private static var sent: [String: [Data]] = [:]

    static func reset() { lock.withLock { (answers, sent) = ([:], [:]) } }

    /// Replaces what `path` answers, after any drops still to come.
    static func answer(_ path: String, _ body: String, status: Int = 200) {
        lock.withLock { answers[path] = (answers[path] ?? []).filter { $0.status == 0 } + [(status, body)] }
    }

    static func drop(_ path: String) { lock.withLock { answers[path, default: []].append((0, "")) } }

    static func bodies(_ path: String) -> [[String: Any]] {
        lock.withLock { sent[path] ?? [] }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = (request.url?.path ?? "").replacingOccurrences(of: "/api/session/s_a/", with: "")
        var data = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
            stream.close()
        }
        let answer = Self.lock.withLock { () -> (status: Int, body: String) in
            Self.sent[path, default: []].append(data)
            guard let all = Self.answers[path], let first = all.first else { return (404, #"{"error":"no such endpoint"}"#) }
            if all.count > 1 { Self.answers[path] = Array(all.dropFirst()) }
            return first
        }
        if answer.status == 0 { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
