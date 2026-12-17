import UserNotifications
import XCTest
@testable import DiriPhone

/// A relay and a Mac in memory: records every request and answers by path.
final class PushStub: URLProtocol, @unchecked Sendable {
    struct Seen: Sendable {
        var method: String
        var url: URL
        var body: [String: String]
        var auth: String? = nil
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _seen: [Seen] = []
    nonisolated(unsafe) private static var answers: [String: (Int, String)] = [:]
    nonisolated(unsafe) private static var hooks: [String: @Sendable () -> Void] = [:]

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PushStub.self]
        return configuration
    }

    static func reset() {
        lock.withLock {
            _seen = []
            hooks = [:]
            answers = ["/v1/devices": (200, #"{"push_id":"p_1","secret":"s3cret"}"#),
                       "/api/health": (200, #"{"ok":true,"host":"Studio","daemon":"connected","app":"odin","features":["approvals","push"]}"#)]
        }
    }

    /// Requests to `path` fail as if the Mac could not be reached.
    static func failTransport(_ path: String) {
        lock.withLock { answers[path] = (-1, "") }
    }

    /// Runs `hook` when a request to `path` arrives, before it is answered.
    static func before(_ path: String, _ hook: @escaping @Sendable () -> Void) {
        lock.withLock { hooks[path] = hook }
    }

    static func answer(_ path: String, _ status: Int, _ body: String = "{}") {
        lock.withLock { answers[path] = (status, body) }
    }

    /// Requests to `path` (the Mac's own probing is left out).
    static func seen(_ path: String) -> [Seen] {
        lock.withLock { _seen.filter { $0.url.path == path } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let body = object.compactMapValues { $0 as? String }
        Self.lock.withLock { Self.hooks[url.path] }?()
        let (status, text) = Self.lock.withLock {
            Self._seen.append(Seen(method: request.httpMethod ?? "GET", url: url, body: body,
                                   auth: request.value(forHTTPHeaderField: "Authorization")))
            if url.path.hasPrefix("/api/session/"), url.path.hasSuffix("/approval") { return Self.answers["approval"] ?? (200, "{}") }
            return Self.answers[url.path] ?? (url.path == "/api/push" || url.path.hasPrefix("/v1/devices/") ? (200, "{}") : (404, "{}"))
        }
        if status < 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class Memory: SecretStore, @unchecked Sendable {
    var items: [String: Data] = [:]
    var refuses = false
    func read(_ account: String) -> Data? { items[account] }
    func write(_ account: String, _ data: Data?) -> Bool {
        guard !refuses else { return false }
        items[account] = data
        return true
    }
}

@MainActor
final class PushTests: XCTestCase {
    private let mac = DiriClient.Endpoint(baseURL: URL(string: "http://studio:7380")!, token: "t")

    override func setUp() {
        super.setUp()
        PushStub.reset()
    }

    private func center(gateways: [Gateway]? = nil, defaults: UserDefaults? = nil) -> (PushCenter, AppModel, Memory) {
        let macs = Memory()
        _ = GatewayStore.save(gateways ?? [Gateway(id: "studio", name: "Studio", endpoint: mac)], to: macs)
        let model = AppModel(store: macs, transport: PushStub.configuration())
        let secrets = Memory()
        let defaults = defaults ?? UserDefaults(suiteName: "push-tests-\(UUID().uuidString)")!
        let relay = PushRelay(base: URL(string: "http://relay.test")!, configuration: PushStub.configuration())
        let push = PushCenter(model: model, store: secrets, defaults: defaults, relay: relay, env: "sandbox")
        push.registerWithSystem = {}
        push.unregisterWithSystem = {}
        push.deviceName = "Test iPhone"
        model.onProbed = nil // tests drive the retry themselves
        return (push, model, secrets)
    }

    // MARK: - Payloads

    func testReadsAnApprovalPush() {
        let payload = PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "s_migrate", "approval_id": "ap_1"])
        XCTAssertEqual(payload, PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "s_migrate", "approval_id": "ap_1"]))
        XCTAssertEqual(payload?.kind, .approval)
        XCTAssertEqual(payload?.sessionID, "s_migrate")
        XCTAssertEqual(payload?.approvalID, "ap_1")
    }

    func testAPushWithoutAnApprovalOnlyOpensTheSession() {
        let noID = PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "s_1"])
        XCTAssertEqual(noID?.kind, .session)
        XCTAssertNil(noID?.approvalID)
        let plain = PushPayload(userInfo: ["aps": ["category": "DIRI_SESSION"], "session_id": "s_1", "approval_id": "ap_1"])
        XCTAssertEqual(plain?.kind, .session)
        XCTAssertNil(plain?.approvalID)
    }

    func testIgnoresPushesWithoutAUsableSession() {
        XCTAssertNil(PushPayload(userInfo: ["aps": ["category": "DIRI_SESSION"]]))
        XCTAssertNil(PushPayload(userInfo: ["aps": [:], "session_id": "a b"]))
        XCTAssertNil(PushPayload(userInfo: ["aps": [:], "session_id": ""]))
    }

    func testCategoriesOfferAllowOnceAndDeny() throws {
        let approval = try XCTUnwrap(PushAction.categories.first { $0.identifier == "DIRI_APPROVAL" })
        XCTAssertEqual(approval.actions.map(\.identifier), ["allow", "deny"])
        XCTAssertEqual(approval.actions.map(\.title), ["Allow once", "Deny"])
        XCTAssertTrue(approval.actions[0].options.contains(.authenticationRequired))
        XCTAssertTrue(approval.actions[1].options.contains(.destructive))
        XCTAssertTrue(try XCTUnwrap(PushAction.categories.first { $0.identifier == "DIRI_SESSION" }).actions.isEmpty)
        XCTAssertEqual(PushAction.decision(for: "allow"), .allow)
        XCTAssertEqual(PushAction.decision(for: "deny"), .deny)
        XCTAssertNil(PushAction.decision(for: UNNotificationDefaultActionIdentifier))
    }

    // MARK: - Relay

    func testRelayEnvironmentAndAddress() throws {
        XCTAssertEqual(PushRelay.environment(debug: true), "sandbox")
        XCTAssertEqual(PushRelay.environment(debug: false), "production")
        XCTAssertEqual(PushRelay.base(arguments: []), URL(string: "https://push.diri.sh"))
        XCTAssertEqual(PushRelay.base(arguments: ["-pushRelay", "http://127.0.0.1:7391"]), URL(string: "http://127.0.0.1:7391"))
        XCTAssertEqual(PushRelay.base(arguments: ["-pushRelay"]), PushRelay.defaultBase)
        XCTAssertEqual(PushRelay.hex(Data([0x0a, 0xff, 0x00])), "0aff00")
        XCTAssertEqual(Data(hexString: "0aff00"), Data([0x0a, 0xff, 0x00]))
        XCTAssertNil(Data(hexString: "abc"))

        let request = try PushRelay(base: PushRelay.defaultBase).registerRequest(token: "abcd", env: "production")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://push.diri.sh/v1/devices")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(body, ["token": "abcd", "env": "production"])
    }

    // MARK: - Registration

    func testTurningOnRegistersWithTheRelayThenEveryMac() async throws {
        let second = DiriClient.Endpoint(baseURL: URL(string: "http://forge:7380")!, token: "t2")
        let (push, _, secrets) = center(gateways: [Gateway(id: "studio", name: "Studio", endpoint: mac), Gateway(id: "forge", name: "forge", endpoint: second)])
        let on = await push.setOn(true, authorize: { true })
        XCTAssertTrue(on)
        XCTAssertTrue(push.isOn)
        await push.didRegister(token: Data([0xab, 0xcd]))

        let relay = PushStub.seen("/v1/devices")
        XCTAssertEqual(relay.count, 1)
        XCTAssertEqual(relay.first?.method, "POST")
        XCTAssertEqual(relay.first?.body, ["token": "abcd", "env": "sandbox"])
        let macs = PushStub.seen("/api/push")
        XCTAssertEqual(Set(macs.compactMap(\.url.host)), ["studio", "forge"])
        XCTAssertTrue(macs.allSatisfy { $0.method == "POST" && $0.body == ["push_id": "p_1", "secret": "s3cret", "name": "Test iPhone"] })
        XCTAssertEqual(push.registration?.pushID, "p_1")
        XCTAssertNotNil(secrets.read(PushCenter.account))

        // The same token again: the relay is not asked, and Macs that have it are not told twice.
        await push.didRegister(token: Data([0xab, 0xcd]))
        XCTAssertEqual(PushStub.seen("/v1/devices").count, 1)
        XCTAssertEqual(PushStub.seen("/api/push").count, 2)
    }

    func testAMacWithoutPushIsNotTold() async {
        PushStub.answer("/api/health", 200, #"{"ok":true,"host":"Studio","daemon":"connected","features":["approvals"]}"#)
        let (push, _, _) = center()
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: Data([0xab]))
        XCTAssertEqual(push.registration?.pushID, "p_1")
        XCTAssertTrue(PushStub.seen("/api/push").isEmpty)
    }

    func testRefusedPermissionLeavesItOff() async {
        let (push, _, _) = center()
        let on = await push.setOn(true, authorize: { false })
        XCTAssertFalse(on)
        XCTAssertFalse(push.isOn)
        await push.didRegister(token: Data([0x01]))
        XCTAssertTrue(PushStub.seen("/v1/devices").isEmpty)
    }

    func testARelayFailureTellsNoMacAndIsTriedAgain() async {
        let (push, _, secrets) = center()
        _ = await push.setOn(true, authorize: { true })
        PushStub.answer("/v1/devices", 503)
        await push.didRegister(token: Data([0x01]))
        XCTAssertNil(push.registration)
        XCTAssertNil(secrets.read(PushCenter.account))
        XCTAssertTrue(PushStub.seen("/api/push").isEmpty)

        PushStub.answer("/v1/devices", 200, #"{"push_id":"p_2","secret":"x"}"#)
        await push.didRegister(token: Data([0x01]))
        XCTAssertEqual(push.registration?.pushID, "p_2")
        XCTAssertEqual(PushStub.seen("/api/push").count, 1)
    }

    func testARegistrationThatCannotBeSavedStillReachesTheMacs() async {
        let (push, _, secrets) = center()
        secrets.refuses = true
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: Data([0xab]))
        XCTAssertEqual(push.registration?.pushID, "p_1")
        XCTAssertEqual(PushStub.seen("/api/push").count, 1)
    }

    func testTurningOffRemovesThisPhoneFromTheMacs() async {
        let (push, _, secrets) = center()
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: Data([0xab]))
        var unregistered = false
        push.unregisterWithSystem = { unregistered = true }
        let off = await push.setOn(false)
        // Off on the phone before any request goes out.
        XCTAssertFalse(off)
        XCTAssertFalse(push.isOn)
        XCTAssertTrue(unregistered)
        XCTAssertNil(push.registration)
        XCTAssertNil(secrets.read(PushCenter.account))
        await push.cleanupTask?.value
        let delete = PushStub.seen("/api/push").filter { $0.method == "DELETE" }
        XCTAssertEqual(delete.map(\.body), [["push_id": "p_1"]])
        let relay = PushStub.seen("/v1/devices/p_1")
        XCTAssertEqual(relay.map(\.method), ["DELETE"])
        XCTAssertEqual(relay.first?.auth, "Bearer s3cret")
        XCTAssertTrue(push.pendingCleanups.isEmpty)
    }

    func testAMacThatCannotBeReachedIsCleanedUpAtTheNextLaunch() async {
        let (push, model, secrets) = center()
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: Data([0xab]))
        PushStub.failTransport("/api/push")
        _ = await push.setOn(false)
        await push.cleanupTask?.value
        XCTAssertEqual(push.pendingCleanups, [PushCleanup(pushID: "p_1", secret: "s3cret", relay: false, macs: ["studio"])])
        XCTAssertNotNil(secrets.read(PushCenter.cleanupAccount))

        // Next launch, the Mac answers.
        PushStub.reset()
        let next = PushCenter(model: model, store: secrets, defaults: UserDefaults(suiteName: "push-tests-\(UUID().uuidString)")!,
                              relay: PushRelay(base: URL(string: "http://relay.test")!, configuration: PushStub.configuration()), env: "sandbox")
        next.registerWithSystem = {}
        model.onProbed = nil
        next.start(center: .current())
        await next.cleanupTask?.value
        XCTAssertEqual(PushStub.seen("/api/push").map(\.method), ["DELETE"])
        XCTAssertTrue(next.pendingCleanups.isEmpty)
        XCTAssertNil(secrets.read(PushCenter.cleanupAccount))
    }

    func testRetryableAnswersKeepTheCleanupAndGoneAnswersClearIt() async {
        let (push, _, _) = center()
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: Data([0xab]))
        PushStub.answer("/v1/devices/p_1", 503)
        PushStub.answer("/api/push", 500)
        _ = await push.setOn(false)
        await push.cleanupTask?.value
        XCTAssertEqual(push.pendingCleanups, [PushCleanup(pushID: "p_1", secret: "s3cret", relay: true, macs: ["studio"])])

        // The relay says the device is gone, the Mac refuses for good: both done.
        PushStub.answer("/v1/devices/p_1", 404)
        PushStub.answer("/api/push", 400)
        await push.cleanUp()
        XCTAssertTrue(push.pendingCleanups.isEmpty)
        XCTAssertTrue(PushCleanup.retryable(429))
        XCTAssertTrue(PushCleanup.retryable(408))
        XCTAssertFalse(PushCleanup.retryable(410))
    }

    func testARegistrationThatReturnsAfterTurningOffIsRemovedNotKept() async {
        let (push, _, secrets) = center()
        _ = await push.setOn(true, authorize: { true })
        push.registerWithRelay = { [weak push] _, _ in
            _ = await push?.setOn(false)
            return PushRegistration(pushID: "p_late", secret: "late", token: "ab", env: "sandbox")
        }
        await push.didRegister(token: Data([0xab]))
        await push.cleanupTask?.value
        XCTAssertNil(push.registration)
        XCTAssertNil(secrets.read(PushCenter.account))
        XCTAssertTrue(PushStub.seen("/api/push").isEmpty)
        let relay = PushStub.seen("/v1/devices/p_late")
        XCTAssertEqual(relay.map(\.method), ["DELETE"])
        XCTAssertEqual(relay.first?.auth, "Bearer late")
        XCTAssertTrue(push.pendingCleanups.isEmpty)
    }

    func testAMacRegistrationThatLandsAfterTurningOffIsRemovedAgain() async {
        nonisolated(unsafe) let defaults = UserDefaults(suiteName: "push-tests-\(UUID().uuidString)")!
        let (push, _, _) = center(defaults: defaults)
        _ = await push.setOn(true, authorize: { true })
        // Turned off while the Mac's POST is in flight.
        PushStub.before("/api/push") { defaults.set(false, forKey: PushCenter.wantedKey) }
        await push.didRegister(token: Data([0xab]))
        await push.cleanupTask?.value
        XCTAssertEqual(PushStub.seen("/api/push").map(\.method), ["POST", "DELETE"])
        XCTAssertEqual(PushStub.seen("/api/push").last?.body, ["push_id": "p_1"])
        XCTAssertTrue(push.toldMacs.isEmpty)
        XCTAssertTrue(push.pendingCleanups.isEmpty)
    }

    func testCleanupsQueuedWhileAPassRunsAreNotLost() async {
        let (push, _, _) = center()
        PushStub.failTransport("/api/push")
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: Data([0xab]))
        _ = await push.setOn(false) // queues p_1 and starts a pass
        PushStub.answer("/v1/devices", 200, #"{"push_id":"p_2","secret":"s2"}"#)
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: Data([0xcd]))
        _ = await push.setOn(false) // queues p_2 while the first pass may still run
        await push.cleanupTask?.value
        XCTAssertEqual(Set(push.pendingCleanups.map(\.pushID)), ["p_1", "p_2"])
        XCTAssertTrue(push.pendingCleanups.allSatisfy { !$0.relay && $0.macs == ["studio"] })
    }

    func testAMacThatMissedTheRegistrationIsToldAfterItsNextHealthCheck() async {
        let (push, model, _) = center()
        _ = await push.setOn(true, authorize: { true })
        PushStub.answer("/api/push", 503)
        await push.didRegister(token: Data([0xab]))
        XCTAssertEqual(PushStub.seen("/api/push").count, 1)
        XCTAssertTrue(push.toldMacs.isEmpty)

        PushStub.answer("/api/push", 200)
        // What onProbed starts after a successful health check (an earlier check may still be running).
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            await model.reprobe()
            await push.tellMacs(reachableOnly: true)
            if push.toldMacs.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        } while push.toldMacs.isEmpty && ContinuousClock.now < deadline
        XCTAssertEqual(push.toldMacs, ["studio"])
        XCTAssertEqual(PushStub.seen("/api/push").filter { $0.method == "POST" }.count, 2)

        // Told once per foreground: not again now, again after the app comes back.
        let before = PushStub.seen("/api/push").count
        await push.tellMacs(reachableOnly: true)
        XCTAssertEqual(PushStub.seen("/api/push").count, before)
        model.setActive(false)
        model.setActive(true)
        XCTAssertTrue(push.toldMacs.isEmpty)
        await push.tellMacs(reachableOnly: true)
        XCTAssertEqual(PushStub.seen("/api/push").count, before + 1)
    }

    func testRemoteTerminalIdsAndVersionedApprovalsPassThrough() async throws {
        XCTAssertTrue(SessionLink.isSessionID("r:0123456789ab"))
        XCTAssertEqual(URL(string: "diri://session/r:0123456789ab").flatMap(SessionLink.id(from:)), "r:0123456789ab")
        XCTAssertFalse(SessionLink.isSessionID("r 1"))
        XCTAssertFalse(SessionLink.isSessionID(String(repeating: "a", count: 129)))

        let (push, _, _) = center()
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "r:0123456789ab", "approval_id": "codex-1@3"]))
        XCTAssertEqual(payload.approvalID, "codex-1@3")
        await push.handle(action: "allow", payload: payload)
        let answers = PushStub.seen("/api/session/r:0123456789ab/approval")
        XCTAssertEqual(answers.map(\.body), [["id": "codex-1@3", "decision": "allow"]])
    }

    // MARK: - Answering

    func testAllowAndDenyAnswerTheApproval() async throws {
        let (push, _, _) = center()
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "s_migrate", "approval_id": "ap_1"]))
        await push.handle(action: "allow", payload: payload)
        await push.handle(action: "deny", payload: payload)
        let answers = PushStub.seen("/api/session/s_migrate/approval")
        XCTAssertEqual(answers.map(\.method), ["POST", "POST"])
        // The Mac accepts exactly "allow", "always" and "deny".
        XCTAssertEqual(answers.map(\.body), [["id": "ap_1", "decision": "allow"], ["id": "ap_1", "decision": "deny"]])
        XCTAssertEqual(ApprovalDecision.allow.rawValue, "allow")
        XCTAssertEqual(ApprovalDecision.deny.rawValue, "deny")
        XCTAssertEqual(answers.first?.url.host, "studio")
    }

    func testAnAnsweredPromptIsNotRetriedOnAnotherMac() async throws {
        let second = DiriClient.Endpoint(baseURL: URL(string: "http://forge:7380")!, token: "t2")
        let (push, _, _) = center(gateways: [Gateway(id: "studio", name: "Studio", endpoint: mac), Gateway(id: "forge", name: "forge", endpoint: second)])
        PushStub.answer("approval", 409, #"{"error":"already answered"}"#)
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "s_1", "approval_id": "ap_1"]))
        let answered = await push.answer(.allow, payload)
        XCTAssertFalse(answered)
        XCTAssertEqual(PushStub.seen("/api/session/s_1/approval").count, 1)
    }

    func testAMacWithoutTheSessionIsSkipped() async throws {
        let second = DiriClient.Endpoint(baseURL: URL(string: "http://forge:7380")!, token: "t2")
        let (push, _, _) = center(gateways: [Gateway(id: "studio", name: "Studio", endpoint: mac), Gateway(id: "forge", name: "forge", endpoint: second)])
        PushStub.answer("approval", 404, #"{"error":"no such session"}"#)
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "s_1", "approval_id": "ap_1"]))
        let answered = await push.answer(.deny, payload)
        XCTAssertFalse(answered)
        XCTAssertEqual(Set(PushStub.seen("/api/session/s_1/approval").compactMap(\.url.host)), ["studio", "forge"])
    }

    func testTappingOpensTheSession() async throws {
        let (push, model, _) = center()
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_SESSION"], "session_id": "s_migrate"]))
        await push.handle(action: UNNotificationDefaultActionIdentifier, payload: payload)
        XCTAssertEqual(model.selectedSessionID, "s_migrate")
        XCTAssertTrue(PushStub.seen("/api/session/s_migrate/approval").isEmpty)
    }

    func testNoBannerForTheSessionOnScreen() throws {
        let (push, model, _) = center()
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": [:], "session_id": "s_1"]))
        XCTAssertEqual(push.presentation(for: payload, appActive: true), [.banner, .list, .sound])
        model.selectedSessionID = "s_1"
        XCTAssertEqual(push.presentation(for: payload, appActive: true), [])
        XCTAssertEqual(push.presentation(for: payload, appActive: false), [.banner, .list, .sound])
    }
}
