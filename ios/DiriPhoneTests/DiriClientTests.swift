import XCTest
@testable import DiriPhone

/// The requests are a contract with `diri-web`. A wrong path, a missing token
/// header or a mis-shaped body all surface as "the daemon is not reachable",
/// so they are worth pinning down here rather than discovering on a phone.
final class DiriClientTests: XCTestCase {
    private var client: DiriClient!

    override func setUp() {
        super.setUp()
        StubProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        client = DiriClient(
            endpoint: .init(baseURL: URL(string: "http://forge:7380")!, token: "tok"),
            configuration: configuration
        )
    }

    override func tearDown() {
        StubProtocol.reset()
        client = nil
        super.tearDown()
    }

    func testSessionsCarriesTheTokenHeader() async throws {
        StubProtocol.respond(json: #"{"host":"forge","sessions":[],"projects":[]}"#)
        _ = try await client.sessions()
        let request = try XCTUnwrap(StubProtocol.lastRequest)
        XCTAssertEqual(request.url?.path, "/api/sessions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Diri-Token"), "tok")
        XCTAssertEqual(request.httpMethod, "GET")
    }

    /// The Mac has no route for a 1.0 agent's menu: the choice is typed.
    func testATerminalMenuIsAnsweredWithItsNumber() async throws {
        let menu = try XCTUnwrap(AgentAsk(menu: .init(promptExcerpt: "Proceed?", options: ["Yes", "Yes, always", "No"])))
        StubProtocol.respond(json: #"{"ok":true}"#)
        try await client.answer(menu, [(question: "Proceed?", labels: ["No"], text: nil)], sessionID: "s_a")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/s_a/input")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: Any]
        XCTAssertEqual(body?["data"] as? String, Data("3".utf8).base64EncodedString())

        let ask = AgentAsk(id: "q1", questions: menu.questions)
        try await client.answer(ask, [(question: "Proceed?", labels: ["No"], text: nil)], sessionID: "s_a")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/s_a/answer")
    }

    func testAccountsAndSigningIn() async throws {
        func sent() throws -> [String: AnyHashable] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: AnyHashable])
        }
        StubProtocol.respond(json: AccountsTests.list)
        let list = try await client.accounts()
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/accounts")
        XCTAssertEqual(list.accounts.map(\.id), ["claude", "a_work", "codex"])
        _ = try await client.useAccount("a_work")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/accounts/use")
        XCTAssertEqual(try sent(), ["id": "a_work"])
        _ = try await client.removeAccount("a_work")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/accounts/remove")
        _ = try await client.rotateAccounts(true)
        XCTAssertEqual(try sent(), ["on": true])
        try await client.endSignIn("s_1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/accounts/signin/end")
        XCTAssertEqual(try sent(), ["session": "s_1"])

        StubProtocol.respond(json: #"{"ok":true}"#)
        try await client.runSignIn("s_1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/accounts/signin/run")
        try await client.retry(sessionID: "s_1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/s_1/try-again")

        XCTAssertEqual(AgentLogin.again(agent: "claude").body as? [String: AnyHashable], ["agent": "claude"])
        XCTAssertEqual(AgentLogin.another(agent: "codex").body as? [String: AnyHashable], ["agent": "codex", "add": true])
        XCTAssertEqual(AgentLogin.account("a_old").body as? [String: AnyHashable], ["id": "a_old"])

        // The Mac's own words reach the person.
        StubProtocol.respond(json: #"{"error":"That account isn't signed in."}"#, status: 409)
        do {
            _ = try await client.useAccount("a_old")
            XCTFail("a refusal passed for an answer")
        } catch {
            XCTAssertEqual(error.localizedDescription, "That account isn't signed in.")
        }
    }

    func testInputNamesTheBatchAndLearnsWhetherResendIsSafe() async throws {
        StubProtocol.respond(json: #"{"ok":true,"once":true}"#)
        let once = try await client.input(Array("hi\r".utf8), to: "s_a", batchID: "b1")
        XCTAssertTrue(once)
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/s_a/input")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(StubProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["id"] as? String, "b1")
        XCTAssertEqual(body["data"] as? String, Data("hi\r".utf8).base64EncodedString())

        // An older gateway answers without `once`: never resend to it.
        StubProtocol.respond(json: #"{"ok":true}"#)
        let older = try await client.input([0x03], to: "s_a", batchID: "b2")
        XCTAssertFalse(older)
    }

    @MainActor
    func testOnlyDroppedLinksAreRetried() {
        XCTAssertTrue(TerminalSession.isTransient(DiriClient.Failure.daemonUnreachable("lost")))
        XCTAssertTrue(TerminalSession.isTransient(DiriClient.Failure.http(502, "engine timeout")))
        XCTAssertFalse(TerminalSession.isTransient(DiriClient.Failure.http(400, "no such session")))
        XCTAssertFalse(TerminalSession.isTransient(DiriClient.Failure.unauthorized))
    }

    func testPairingRejectsUnsafeOrAmbiguousURLs() {
        for link in ["file:///tmp?token=t", "ftp://host?token=t", "http://user:pass@host?token=t",
                     "http://host?token=a&token=b", "http://host?token=t#secret", "http://host"] {
            XCTAssertNil(DiriClient.Endpoint(enrolmentURL: link), link)
        }
        let endpoint = DiriClient.Endpoint(enrolmentURL: " http://100.90.0.2:7380/?token=test \n")
        XCTAssertEqual(endpoint?.token, "test")
        XCTAssertEqual(endpoint?.baseURL.absoluteString, "http://100.90.0.2:7380")
    }

    func testAnAddressTypedByHandTakesTheCodeOrTheLinkItCameIn() {
        func link(_ address: String, _ code: String) -> String? { DiriClient.Endpoint.enrolmentLink(address: address, code: code) }
        XCTAssertEqual(link(" 100.64.0.1 ", "abc\n"), "http://100.64.0.1:7380?token=abc")
        XCTAssertEqual(link("mac.example:9000", "http://100.90.0.2:7380/?token=abc"), "http://mac.example:9000?token=abc")
        XCTAssertEqual(link("https://mac.example", "abc"), "https://mac.example?token=abc")
        XCTAssertEqual(link("HTTPS://Mac.example:443/", "abc"), "https://mac.example?token=abc")
        XCTAssertEqual(link("https://mac.example:8443", "abc"), "https://mac.example:8443?token=abc")
        XCTAssertEqual(link("mac:65535", "abc"), "http://mac:65535?token=abc")
        for code in ["", "a b", "http://mac:7380/"] { XCTAssertNil(link("mac", code), code) }
        // What the Mac refuses (test_phone_address_takes_only_an_address).
        for address in ["", " ", "localhost", "LOCALHOST", "foo.localhost:7380", "127.0.0.1:7380", "127.1.2.3", "0.0.0.0", "100.64.0",
                        "100.64.0.1.5", "100.64.0.256", "mac:0", "mac:65536", "mac:99999999999999999999", "mac:", "mac:73a", "mac:+80", "a:1:2",
                        "[::1]:7380", "ftp://mac", "http://", "me@mac", "me:pass@mac", "mac/path", "mac?token=x", "mac#x", "my mac", "mac\"",
                        "mac\r\nx", "-mac", "mac..net", "mac.", "m\u{E4}c"] {
            XCTAssertNil(link(address, "abc"), address)
        }
    }

    func testRemoteWorktreeSpawnCarriesHostAndMainExplicitly() async throws {
        StubProtocol.respond(json: """
        {"id":"s_9","kind":{"shell":{}},"cwd":"/r-wt","projectID":"p","title":"shell",
         "host":"remote-a","status":{"starting":{}},"pinned":false,"createdAt":1,"updatedAt":1}
        """)
        let record = try await client.spawn(kind: "shell", cwd: "/r", prompt: "build",
            host: "remote-a", worktree: true, branch: "phone/fix")
        XCTAssertEqual(record.host, "remote-a")
        let body = try XCTUnwrap(StubProtocol.lastBody)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["host"] as? String, "remote-a")
        XCTAssertEqual(json["worktree"] as? Bool, true)
        XCTAssertEqual(json["base"] as? String, "main")
        XCTAssertEqual(json["branch"] as? String, "phone/fix")
        XCTAssertEqual(StubProtocol.lastRequest?.timeoutInterval, 330)
    }

    func testSkillsOfAChatAndOfAFolder() async throws {
        StubProtocol.respond(json: """
        {"agent":"claude","cwd":"/repo","remote":false,
         "commands":[{"name":"review","description":"Review it","argumentHint":"<branch>","builtin":false,"skill":true,"userInvocationOnly":false},
                     {"name":"init"},{"description":"no name"}],
         "skills":[{"name":"better-ui","description":"Polish"},{"name":7}]}
        """)
        let list = try await client.skills(sessionID: "r:d1/a")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.absoluteString, "http://forge:7380/api/session/r%3Ad1%2Fa/skills")
        XCTAssertEqual(list.commands, [.init(name: "review", description: "Review it", argumentHint: "<branch>"), .init(name: "init")], "a row it can't read is left out")
        XCTAssertEqual(list.skills, [.init(name: "better-ui", description: "Polish")])

        _ = try await client.skills(sessionID: "s_1", model: "gpt-5.6")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.query, "model=gpt%2D5%2E6")

        StubProtocol.respond(json: #"{"agent":"","cwd":"","remote":true,"commands":[],"skills":[]}"#)
        let none = try await client.skills(cwd: "/code/c++ & more", model: "", agent: "claude")
        XCTAssertEqual(none, .init())
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/skills")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.query, "agent=claude&cwd=%2Fcode%2Fc%2B%2B%20%26%20more", "a plus stays a plus")
    }

    func testExpandingASkillAsksByName() async throws {
        StubProtocol.respond(json: #"{"name":"deploy","description":"Ship","body":"Do it.\n","truncated":false}"#)
        let skill = try await client.expandSkill("deploy", sessionID: "s_1")
        XCTAssertEqual(skill.body, "Do it.\n")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/s_1/skills/expand")
        XCTAssertEqual(StubProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: String], ["name": "deploy"])

        _ = try await client.expandSkill("deploy", cwd: "/repo")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/skills/expand")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: String], ["name": "deploy", "cwd": "/repo"])

        StubProtocol.respond(json: #"{"error":"no such skill"}"#, status: 404)
        do {
            _ = try await client.expandSkill("gone", sessionID: "s_1")
            XCTFail("a missing skill is an error")
        } catch let failure as DiriClient.Failure {
            XCTAssertEqual(failure.sentence, "no such skill")
        }
    }

    func testReadinessUsesTheSelectedHostAndIncludesShell() async throws {
        StubProtocol.respond(json: #"{"agents":[{"kind":"shell","binary":""},{"kind":"codex","binary":"codex","path":"/bin/codex"},{"kind":"claude-code","binary":"claude"}]}"#)
        let agents = try await client.agents(host: "remote-a")
        XCTAssertEqual(agents.map(\.kind.id), ["shell", "codex"])
        XCTAssertEqual(StubProtocol.lastRequest?.url?.query, "host=remote-a")
    }

    func testDirectoryPathsAreEncodedAsQueryData() async throws {
        StubProtocol.respond(json: #"{"path":"/repo","entries":[],"truncated":false}"#)
        _ = try await client.directories(host: "remote-a", path: "/repo & other/#folder")
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(StubProtocol.lastRequest?.url), resolvingAgainstBaseURL: true))
        XCTAssertEqual(components.path, "/api/directories")
        XCTAssertEqual(components.queryItems?.first { $0.name == "path" }?.value, "/repo & other/#folder")
        XCTAssertEqual(components.queryItems?.first { $0.name == "host" }?.value, "remote-a")
    }

    func testRemoteProjectRetainsHostIdentity() throws {
        let project = try JSONDecoder().decode(Project.self, from: Data(#"{"id":"p1","root":"/repo","name":"Project","host":"remote-a"}"#.utf8))
        XCTAssertEqual(project.host, "remote-a")
    }

    func testChangesUsesTheSessionEndpoint() async throws {
        StubProtocol.respond(json: #"{"patch":"+new","repoRoot":"/repo","truncated":false}"#)
        let diff = try await client.diff(sessionID: "s_1")
        XCTAssertEqual(diff.patch, "+new")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/s_1/diff")
    }

    func testProjectsAreOptionalForOlderServers() async throws {
        // A `diri-web` that predates the projects field must not break the app.
        StubProtocol.respond(json: #"{"host":"forge","sessions":[]}"#)
        let payload = try await client.sessions()
        XCTAssertNil(payload.projects)
        XCTAssertEqual(payload.host, "forge")
    }

    func testSendPostsTextAndSubmitFlag() async throws {
        StubProtocol.respond(json: #"{"ok":true}"#)
        try await client.send(text: "hello", to: "s_1")
        let request = try XCTUnwrap(StubProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/session/s_1/send")
        let body = try XCTUnwrap(StubProtocol.lastBody)
        let json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: body) as? [String: Any]
        )
        XCTAssertEqual(json["text"] as? String, "hello")
        XCTAssertEqual(json["submit"] as? Bool, true)
    }

    /// Keys go as `submit: false`, which `diri-web` writes to the PTY verbatim.
    /// Submitting them would frame the escape sequence as a bracketed paste and
    /// append an Enter, turning ⌃C into a typed prompt.
    func testKeysUseTheirWireName() async throws {
        StubProtocol.respond(json: #"{"ok":true}"#)
        try await client.send(key: .ctrlC, to: "s_1")
        let body = try XCTUnwrap(StubProtocol.lastBody)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["key"] as? String, "ctrl-c")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/s_1/key")
    }

    func testSpawnOmitsAnEmptyPrompt() async throws {
        StubProtocol.respond(json: """
        {"id":"s_9","kind":{"shell":{}},"cwd":"/r","projectID":"/r","title":"shell",
         "status":{"starting":{}},"pinned":false,"createdAt":1.0,"updatedAt":1.0}
        """)
        let record = try await client.spawn(kind: "shell", cwd: "/r", prompt: "   ")
        XCTAssertEqual(record.id, "s_9")
        let body = try XCTUnwrap(StubProtocol.lastBody)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["prompt"], "a whitespace-only prompt must not be sent")
        XCTAssertEqual(json["kind"] as? String, "shell")
    }

    func testA401BecomesUnauthorized() async {
        StubProtocol.respond(json: #"{"error":"unauthorized"}"#, status: 401)
        do {
            _ = try await client.sessions()
            XCTFail("expected an unauthorized failure")
        } catch DiriClient.Failure.unauthorized {
            // expected
        } catch {
            XCTFail("expected unauthorized, got \(error)")
        }
    }

    func testAServerErrorSurfacesItsMessage() async {
        StubProtocol.respond(json: #"{"error":"no such session"}"#, status: 400)
        do {
            _ = try await client.screen(sessionID: "gone")
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("no such session"),
                "got \(error.localizedDescription)"
            )
        }
    }

    /// Session ids are opaque; anything needing escaping must survive the path.
    func testSessionIDsArePercentEncoded() async throws {
        StubProtocol.respond(json: #"{"text":"","cols":80,"rows":24}"#)
        _ = try await client.screen(sessionID: "a b/c")
        let url = try XCTUnwrap(StubProtocol.lastRequest?.url?.absoluteString)
        XCTAssertTrue(url.contains("a%20b"), "spaces must be escaped: \(url)")
    }

    func testHistoryQueriesAndOpensSessions() async throws {
        StubProtocol.respond(json: """
        {"items":[{"key":"sid-1","sid":"sid-1","kind":"transcript","origin":"gui","agent":"claude-code",
          "section":"inMessages","action":"resumeChat","altAction":"resumeTerminal","title":"Lantern parser",
          "project":"~/fun/dirijor","cwd":"/Users/me/fun/dirijor","ts":1765780000000,
          "archived":false,"closed":false,"working":false,"resumable":true,"highlights":[[0,7]]}],"total":1}
        """)
        let list = try await client.history(query: "lantern", limit: 50)
        XCTAssertEqual(list.total, 1)
        XCTAssertEqual(list.items.first?.key, "sid-1")
        XCTAssertEqual(list.items.first?.altAction, "resumeTerminal")
        XCTAssertEqual(list.items.first?.highlights, [[0, 7]])
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(StubProtocol.lastRequest?.url), resolvingAgainstBaseURL: true))
        XCTAssertEqual(components.path, "/api/history")
        XCTAssertEqual(components.queryItems?.first { $0.name == "q" }?.value, "lantern")
        XCTAssertEqual(components.queryItems?.first { $0.name == "limit" }?.value, "50")

        StubProtocol.respond(json: """
        {"id":"rs-sid-1","kind":{"claudeCode":{}},"cwd":"/Users/me/fun/dirijor","projectID":"/Users/me/fun/dirijor",
         "title":"Lantern parser","surface":"chat","status":{"idle":{}},"pinned":false,"createdAt":1,"updatedAt":2}
        """)
        let opened = try await client.openHistory(key: "sid-1", kind: "transcript", mode: "chat")
        XCTAssertEqual(opened.id, "rs-sid-1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/history/open")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(StubProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["key"] as? String, "sid-1")
        XCTAssertEqual(body["kind"] as? String, "transcript")
        XCTAssertEqual(body["mode"] as? String, "chat")
    }

    func testFoldersSearchesAndOpensPaths() async throws {
        StubProtocol.respond(json: """
        {"indexing":false,"items":[{"name":"dirijor","path":"/Users/me/fun/dirijor","displayPath":"~/fun/dirijor",
          "section":"results","git":true,"projectID":"/Users/me/fun/dirijor","highlights":[[0,1],[2,3]]}]}
        """)
        let list = try await client.folders(query: "drj")
        XCTAssertFalse(list.indexing)
        XCTAssertEqual(list.items.count, 1)
        XCTAssertEqual(list.items[0].name, "dirijor")
        XCTAssertTrue(list.items[0].git)
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(StubProtocol.lastRequest?.url), resolvingAgainstBaseURL: true))
        XCTAssertEqual(components.path, "/api/folders")
        XCTAssertEqual(components.queryItems?.first { $0.name == "q" }?.value, "drj")

        StubProtocol.respond(json: #"{"path":"/Users/me/fun/dirijor","projectID":"/Users/me/fun/dirijor","name":"dirijor"}"#)
        let opened = try await client.openFolder(path: "/Users/me/fun/dirijor")
        XCTAssertEqual(opened, .init(path: "/Users/me/fun/dirijor", projectID: "/Users/me/fun/dirijor", name: "dirijor"))
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/folders/open")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(StubProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["path"] as? String, "/Users/me/fun/dirijor")
    }

    @MainActor
    func testPaletteHighlightsHandleUTF8AndBadOffsetsSafely() {
        let text = "café bar"
        // "café" is 5 UTF-8 bytes ("c"=1, "a"=1, "f"=1, "é"=2), " bar" starts at byte 6.
        let attributed = PaletteHighlight.attributed(
            text,
            font: Odin.font(13.5),
            base: Odin.Ink.secondary,
            accent: Odin.Ink.text,
            ranges: [[0, 5], [3, 4], [99, 120]] // valid multi-byte, mid-character (ignored), out-of-bounds (ignored)
        )
        XCTAssertEqual(attributed.string, text)
        var effective = NSRange()
        let color = attributed.attribute(.foregroundColor, at: 0, effectiveRange: &effective) as? UIColor
        XCTAssertEqual(color, Odin.Ink.text)
        XCTAssertEqual(effective, NSRange(location: 0, length: 4))
    }

    func testStepDetailDecodesObjectAndLegacyString() throws {
        let json = """
        {
          "messages": [{
            "id": "m1",
            "role": "agent",
            "text": "Fixed it.",
            "steps": [
              {
                "label": "Edited Auth.swift",
                "kind": "edit",
                "detail": {
                  "tool": "Edit",
                  "filePath": "src/Auth.swift",
                  "diff": "-old\\n+new",
                  "add": 1,
                  "del": 1
                }
              },
              {
                "label": "Run tests",
                "kind": "command",
                "detail": "legacy plain output"
              }
            ]
          }],
          "todos": [
            {"text": "Write parser", "status": "completed"},
            {"text": "Ship UI", "activeForm": "Shipping UI", "status": "in_progress"}
          ],
          "plan": "# Plan\\n\\n1. Ship it.",
          "hasMore": false,
          "seq": 42
        }
        """
        let page = try JSONDecoder().decode(DiriClient.MessagePage.self, from: Data(json.utf8))
        XCTAssertEqual(page.messages.count, 1)
        let steps = try XCTUnwrap(page.messages[0].steps)
        XCTAssertEqual(steps.count, 2)
        XCTAssertEqual(steps[0].detail?.tool, "Edit")
        XCTAssertEqual(steps[0].detail?.filePath, "src/Auth.swift")
        XCTAssertEqual(steps[0].detail?.add, 1)
        XCTAssertEqual(steps[0].detail?.del, 1)
        XCTAssertEqual(steps[0].detail?.hasBody, true)
        XCTAssertEqual(steps[1].detail?.output, "legacy plain output")
        XCTAssertEqual(steps[1].detail?.hasBody, true)
        XCTAssertEqual(page.todos?.count, 2)
        XCTAssertEqual(page.todos?[1].displayLabel, "Shipping UI")
        XCTAssertEqual(page.plan, "# Plan\n\n1. Ship it.")

        // A step that only shows a picture can be opened too.
        let shot = try JSONDecoder().decode(ChatMessage.Step.self, from: Data(#"{"label":"Read shot.png","detail":{"media":["/data/tool-images/tm-1-shot.png"]}}"#.utf8))
        XCTAssertEqual(shot.detail?.media, ["/data/tool-images/tm-1-shot.png"])
        XCTAssertTrue(shot.isInspectable)

        // DiffLine.parse also handles headerless tool diffs.
        let parsed = DiffLine.parse("-old\n+new\n same")
        XCTAssertEqual(parsed.map(\.kind), [.removed, .added, .context])
        XCTAssertEqual(parsed.map(\.text), ["old", "new", "same"])
    }

    func testPlanEndpointPostsAction() async throws {
        StubProtocol.respond(json: #"{"ok":true}"#)
        try await client.plan("approve", sessionID: "t-1")
        XCTAssertEqual(StubProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/t-1/plan")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: String]
        XCTAssertEqual(body?["action"], "approve")
    }

    func testSetModelIncludesEffortWhenProvided() async throws {
        StubProtocol.respond(json: #"{"ok":true}"#)
        try await client.setModel("claude-opus-5-5", effort: "high", sessionID: "t-1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/t-1/model")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: String]
        XCTAssertEqual(body?["model"], "claude-opus-5-5")
        XCTAssertEqual(body?["effort"], "high")
    }

    func testSpawnIncludesEffortHostAndWorktree() async throws {
        StubProtocol.respond(json: """
        {"id":"s1","kind":{"claudeCode":{}},"cwd":"/r","projectID":"p","title":"T","status":{"idle":{}},"createdAt":1,"updatedAt":1,"pinned":false}
        """)
        _ = try await client.spawn(
            kind: "claude-code", cwd: "/repo", prompt: "Fix it",
            host: nil, worktree: true, branch: "feat/fix", base: "main",
            start: .init(surface: "chat", model: "claude-opus-5-5", effort: "max", permission: "auto")
        )
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: Any]
        XCTAssertEqual(body?["effort"] as? String, "max")
        XCTAssertEqual(body?["worktree"] as? Bool, true)
        XCTAssertEqual(body?["branch"] as? String, "feat/fix")
        XCTAssertEqual(body?["base"] as? String, "main")
    }

    func testDecodesApprovalPreviewSubagentAndUsage() async throws {
        let approvalJSON = """
        {"id":"ap_1","title":"Edit file","detail":"src/a.ts","preview":"+line","previewPath":"src/a.ts","createdAt":1000}
        """
        let approval = try JSONDecoder().decode(ApprovalRequest.self, from: Data(approvalJSON.utf8))
        XCTAssertEqual(approval.preview, "+line")
        XCTAssertEqual(approval.previewPath, "src/a.ts")

        let stepJSON = """
        {"label":"Explore auth","kind":"subagent","subagent":{"status":"done","type":"Explore","durationMs":"4200","steps":["Read auth.ts"],"report":"All clear"}}
        """
        let step = try JSONDecoder().decode(ChatMessage.Step.self, from: Data(stepJSON.utf8))
        XCTAssertTrue(step.isInspectable)
        XCTAssertEqual(step.subagent?.type, "Explore")
        XCTAssertEqual(step.subagent?.steps, ["Read auth.ts"])
        XCTAssertEqual(step.subagent?.report, "All clear")

        StubProtocol.respond(json: """
        {"today":{"costUsd":3.2,"inputTokens":100,"outputTokens":50,"cacheReadTokens":200,"cacheWriteTokens":10,"turns":4,"cacheSavingsUsd":1.1},
         "providers":[{"id":"claude","name":"Claude","costUsd":3.2,"tokens":360,"turns":4}],
         "models":[{"name":"claude-opus-4-6","provider":"claude","costUsd":3.2,"tokens":360,"turns":4}],
         "days":[{"dayUnix":1700000000,"costUsd":3.2,"tokens":360,"turns":4}]}
        """)
        let usage = try await client.usage()
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/usage")
        XCTAssertEqual(usage.today.totalTokens, 360)
        XCTAssertEqual(usage.providers.first?.name, "Claude")
        XCTAssertEqual(usage.models.first?.name, "claude-opus-4-6")

        // Unpriced tokens decode cleanly and format like desktop ("—" or "$X.XX+").
        StubProtocol.respond(json: """
        {"today":{"costUsd":3.03,"inputTokens":1000,"outputTokens":0,"cacheReadTokens":0,"cacheWriteTokens":0,"turns":2,"cacheSavingsUsd":0.27,"unpricedTokens":500},
         "providers":[{"id":"claude","name":"Claude Code","costUsd":3.03,"tokens":1000,"turns":2,"unpricedTokens":500}],
         "models":[{"name":"claude-unlisted","provider":"claude","costUsd":0,"tokens":500,"turns":1,"unpricedTokens":500}],
         "days":[{"dayUnix":1700000000,"costUsd":0,"tokens":500,"turns":1,"unpricedTokens":500}]}
        """)
        let unpricedUsage = try await client.usage()
        XCTAssertEqual(unpricedUsage.today.unpricedTokens, 500)
        XCTAssertEqual(UsageView.formatBucketCost(unpricedUsage.today.costUsd, unpricedTokens: unpricedUsage.today.unpricedTokens), "$3.03+")
        XCTAssertEqual(UsageView.formatBucketCost(0, unpricedTokens: 500), "—")
        XCTAssertEqual(UsageView.formatBucketCost(1.5, unpricedTokens: 0), "$1.50")
        let day = try XCTUnwrap(unpricedUsage.days.first)
        XCTAssertEqual(UsageView.barFraction(day: day, peakCost: 0, peakTokens: 500, useTokens: true), 1.0, accuracy: 0.0001)
    }

    func testTriageAndPermissionEndpoints() async throws {
        StubProtocol.respond(json: #"{"ok":true}"#)
        try await client.pin(true, sessionID: "t-1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/t-1/pin")
        let pinBody = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: Bool]
        XCTAssertEqual(pinBody?["pinned"], true)

        try await client.rename("New title", sessionID: "t-1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/t-1/rename")
        let renameBody = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: String]
        XCTAssertEqual(renameBody?["title"], "New title")

        try await client.markUnread(sessionID: "t-1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/t-1/unread")

        try await client.snooze(until: 1_800_000_000, sessionID: "t-1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/t-1/snooze")
        let snoozeBody = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: Int64]
        XCTAssertEqual(snoozeBody?["until"], 1_800_000_000)

        try await client.setPermission("plan", sessionID: "t-1")
        XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/api/session/t-1/permission")
        let permBody = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: String]
        XCTAssertEqual(permBody?["mode"], "plan")
    }

    func testSidebarOutlineSplitsSnoozedShelf() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var s = SessionRecord(
            id: "s1", kind: .claudeCode, cwd: "/r", projectID: "p", title: "Snoozed chat",
            status: .idle, createdAt: 1_699_990_000_000, updatedAt: 1_699_999_000_000,
            pinned: false, surface: .chat, origin: .odin, snoozedUntil: 1_700_003_600_000
        )
        let itemsClosed = SidebarOutline.build([s], projects: [:], state: .init(), now: now)
        XCTAssertTrue(itemsClosed.contains(.snoozed(count: 1, open: false)))
        XCTAssertFalse(itemsClosed.contains { if case .session = $0 { true } else { false } })

        var openState = SidebarOutline.State()
        openState.snoozedOpen = true
        let itemsOpen = SidebarOutline.build([s], projects: [:], state: openState, now: now)
        XCTAssertTrue(itemsOpen.contains(.snoozed(count: 1, open: true)))
        XCTAssertTrue(itemsOpen.contains { if case let .session(row) = $0 { row.id == "s1" && row.snoozed } else { false } })

        // Expired snooze returns to normal project list.
        s.snoozedUntil = 1_699_999_999_000
        let itemsExpired = SidebarOutline.build([s], projects: [:], state: .init(), now: now)
        XCTAssertFalse(itemsExpired.contains { if case .snoozed = $0 { true } else { false } })
    }
}

/// A `URLProtocol` that answers every request from a canned response and
/// records what it was asked.
private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) private static var body = Data()
    nonisolated(unsafe) private static var status = 200
    nonisolated(unsafe) static var lastRequest: URLRequest?
    nonisolated(unsafe) static var lastBody: Data?

    static func reset() {
        body = Data()
        status = 200
        lastRequest = nil
        lastBody = nil
    }

    static func respond(json: String, status: Int = 200) {
        body = Data(json.utf8)
        self.status = status
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        // `URLProtocol` strips the body into a stream, so read it back out.
        Self.lastBody = request.httpBody ?? request.httpBodyStream.map { stream in
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            return data
        }

        let response = HTTPURLResponse(
            url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    // MARK: - Refusals

    func testARefusalIsTheMacsOwnSentence() {
        let busy = DiriClient.Failure.conflict(Data(#"{"error":"It is open in another app."}"#.utf8))
        XCTAssertEqual(busy.sentence, "It is open in another app.")
        XCTAssertEqual(busy.localizedDescription, "It is open in another app.")
        XCTAssertFalse(busy.isAlreadyAnswered)
        XCTAssertEqual(DiriClient.Failure.http(502, "Files are missing.").sentence, "Files are missing.")
        XCTAssertNil(DiriClient.Failure.http(500, "").sentence)
        XCTAssertNil(DiriClient.Failure.daemonUnreachable("lost").sentence, "a lost connection is not a refusal")
        XCTAssertTrue(DiriClient.Failure.conflict(Data(#"{"error":"already answered"}"#.utf8)).isAlreadyAnswered)
    }

    // MARK: - Rows from the event stream

    func testEventsChangeOneRow() throws {
        func row(_ id: String, _ title: String, surface: String? = "chat", project: String = "p") -> String {
            #"{"id":"\#(id)","kind":{"claudeCode":{}},"cwd":"/r","projectID":"\#(project)","title":"\#(title)","status":{"idle":{}},"createdAt":1,"updatedAt":1,"pinned":false\#(surface.map { #","surface":"\#($0)""# } ?? "")}"#
        }
        func event(_ name: String, _ params: String) -> DiriClient.ServerEvent { .init(name: name, data: #"{"seq":1,"params":{\#(params)}}"#) }
        let list = try JSONDecoder().decode(DiriClient.SessionsResponse.self, from: Data(
            #"{"host":"Mac","projects":[{"id":"p","name":"p","root":"/r"}],"sessions":[\#(row("a", "A")),\#(row("b", "B"))]}"#.utf8))
        func after(_ event: DiriClient.ServerEvent) -> (list: [SessionRecord], changed: String?)? {
            var copy = list, row: SessionRecord?
            return copy.apply(event, changed: &row) ? (copy.sessions, row?.id) : nil
        }

        XCTAssertEqual(after(event("session.updated", #""session":\#(row("b", "New"))"#))?.list.map(\.title), ["A", "New"])
        XCTAssertEqual(after(event("session.created", #""session":\#(row("c", "C"))"#))?.list.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(after(event("session.removed", #""sessionID":"a""#))?.list.map(\.id), ["b"])
        XCTAssertEqual(after(event("session.updated", #""session":\#(row("b", "New"))"#))?.changed, "b", "only this row moved nothing")
        XCTAssertNil(after(event("session.created", #""session":\#(row("c", "C"))"#))?.changed)
        XCTAssertNil(after(event("session.removed", #""sessionID":"a""#))?.changed)
        // These need the whole list again.
        XCTAssertNil(after(event("session.updated", #""session":\#(row("b", "New", surface: nil))"#)), "a Diri 1.0 row")
        XCTAssertNil(after(event("session.created", #""session":\#(row("c", "C", project: "q"))"#)), "a project not seen before")
        XCTAssertNil(after(event("sidebar", "")))
        XCTAssertNil(after(event("ready", "")))
    }
}
