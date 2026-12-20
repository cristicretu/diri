import UserNotifications
import XCTest
@testable import DiriPhone

/// Paired Macs in memory: records every request and answers by host/path.
final class PushStub: URLProtocol, @unchecked Sendable {
    struct Seen: Sendable {
        var method: String
        var url: URL
        var body: [String: String]
        var sandbox: Bool?
        var auth: String? = nil
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _seen: [Seen] = []
    nonisolated(unsafe) private static var answers: [String: (Int, String)] = [:]
    nonisolated(unsafe) private static var delays: [String: TimeInterval] = [:]
    nonisolated(unsafe) private static var hooks: [String: @Sendable () -> Void] = [:]
    private let stateLock = NSLock()
    private var stopped = false
    private var pendingWork: DispatchWorkItem?

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PushStub.self]
        return configuration
    }

    static func reset() {
        lock.withLock {
            _seen = []
            hooks = [:]
            delays = [:]
            answers = ["/api/health": (200, #"{"ok":true,"host":"Studio","daemon":"connected","app":"odin","features":["approvals","push"]}"#)]
        }
    }

    /// Requests to `key` (`path` or `"host/path"`) fail as if the Mac could not be reached.
    static func failTransport(_ key: String) {
        lock.withLock { answers[key] = (-1, "") }
    }

    /// Delays responses for `key` (`path` or `"host/path"`) to test parallel multi-Mac lookup.
    static func delay(_ key: String, seconds: TimeInterval) {
        lock.withLock { delays[key] = seconds }
    }

    /// Runs `hook` when a request to `path` arrives, before it is answered.
    static func before(_ path: String, _ hook: @escaping @Sendable () -> Void) {
        lock.withLock { hooks[path] = hook }
    }

    static func answer(_ key: String, _ status: Int, _ body: String = "{}") {
        lock.withLock { answers[key] = (status, body) }
    }

    /// Requests to `path` (the Mac's own probing is left out).
    static func seen(_ path: String) -> [Seen] {
        lock.withLock { _seen.filter { $0.url.path == path } }
    }

    static func allSeen() -> [Seen] {
        lock.withLock { _seen }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let host = url.host ?? ""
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
        let sandbox = object["sandbox"] as? Bool
        Self.lock.withLock { Self.hooks[url.path] }?()
        let hostKey = "\(host)\(url.path)"
        let delaySec = Self.lock.withLock {
            Self.delays[hostKey] ?? Self.delays[host] ?? Self.delays[url.path] ?? 0
        }
        let finish: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let isStopped = self.stateLock.withLock { self.stopped }
            if isStopped { return }
            let (status, text) = Self.lock.withLock {
                Self._seen.append(Seen(method: self.request.httpMethod ?? "GET", url: url, body: body, sandbox: sandbox,
                                       auth: self.request.value(forHTTPHeaderField: "Authorization")))
                if url.path.hasPrefix("/api/session/"), url.path.hasSuffix("/approval") {
                    return Self.answers["\(host):approval"] ?? Self.answers["approval"] ?? (200, "{}")
                }
                return Self.answers[hostKey] ?? Self.answers[url.path] ?? (url.path == "/api/push" ? (200, "{}") : (404, "{}"))
            }
            if status < 0 {
                self.client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(text.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if delaySec > 0 {
            let work = DispatchWorkItem(block: finish)
            stateLock.withLock { pendingWork = work }
            DispatchQueue.global().asyncAfter(deadline: .now() + delaySec, execute: work)
        } else {
            finish()
        }
    }

    override func stopLoading() {
        stateLock.withLock {
            stopped = true
            pendingWork?.cancel()
            pendingWork = nil
        }
    }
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
    private let tokenA = Data(repeating: 0xab, count: 32)
    private let tokenB = Data(repeating: 0xcd, count: 32)
    private var tokenAHex: String { String(repeating: "ab", count: 32) }
    private var tokenBHex: String { String(repeating: "cd", count: 32) }

    override func setUp() {
        super.setUp()
        PushStub.reset()
    }

    private func center(gateways: [Gateway]? = nil, defaults: UserDefaults? = nil, sandbox: Bool = true) -> (PushCenter, AppModel, Memory) {
        let macs = Memory()
        _ = GatewayStore.save(gateways ?? [Gateway(id: "studio", name: "Studio", endpoint: mac)], to: macs)
        let model = AppModel(store: macs, transport: PushStub.configuration())
        let secrets = Memory()
        let defaults = defaults ?? UserDefaults(suiteName: "push-tests-\(UUID().uuidString)")!
        let push = PushCenter(model: model, store: secrets, defaults: defaults, sandbox: sandbox)
        push.registerWithSystem = {}
        push.unregisterWithSystem = {}
        push.deviceName = "Test iPhone"
        var seq = 0
        push.idGenerator = {
            seq += 1
            return "phone_test_\(seq)"
        }
        model.onProbed = nil // tests drive the retry themselves
        return (push, model, secrets)
    }

    // MARK: - Payloads & Security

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

    func testCategoriesOfferOnlyDenyAndNeverBlindAllow() throws {
        let approval = try XCTUnwrap(PushAction.categories.first { $0.identifier == "DIRI_APPROVAL" })
        XCTAssertEqual(approval.actions.map(\.identifier), ["deny"])
        XCTAssertEqual(approval.actions.map(\.title), ["Deny"])
        XCTAssertTrue(approval.actions[0].options.contains(.destructive))
        XCTAssertTrue(approval.actions[0].options.contains(.authenticationRequired))
        XCTAssertTrue(try XCTUnwrap(PushAction.categories.first { $0.identifier == "DIRI_SESSION" }).actions.isEmpty)
        XCTAssertNil(PushAction.decision(for: "allow"))
        XCTAssertEqual(PushAction.decision(for: "deny"), .deny)
        XCTAssertNil(PushAction.decision(for: UNNotificationDefaultActionIdentifier))
    }

    func testHexAndSandboxHelpers() {
        XCTAssertTrue(PushRegistration.sandboxEnvironment(debug: true))
        XCTAssertFalse(PushRegistration.sandboxEnvironment(debug: false))
        XCTAssertEqual(PushRegistration.hex(Data([0x0a, 0xff, 0x00])), "0aff00")
        XCTAssertEqual(Data(hexString: "0aff00"), Data([0x0a, 0xff, 0x00]))
        XCTAssertNil(Data(hexString: "abc"))
        XCTAssertEqual(PushRegistration.makeID().count, 32)
    }

    // MARK: - Direct Mac Registration (Zero Cloud DB)

    func testTurningOnRegistersDirectlyWithEveryMacAndNeverTouchesCloud() async throws {
        let second = DiriClient.Endpoint(baseURL: URL(string: "http://forge:7380")!, token: "t2")
        let (push, _, secrets) = center(gateways: [Gateway(id: "studio", name: "Studio", endpoint: mac), Gateway(id: "forge", name: "forge", endpoint: second)])
        let on = await push.setOn(true, authorize: { true })
        XCTAssertTrue(on)
        XCTAssertTrue(push.isOn)
        await push.didRegister(token: tokenA)

        // No cloud /v1/devices call anywhere.
        XCTAssertTrue(PushStub.allSeen().allSatisfy { !$0.url.path.hasPrefix("/v1/") })
        let macs = PushStub.seen("/api/push")
        XCTAssertEqual(Set(macs.compactMap(\.url.host)), ["studio", "forge"])
        XCTAssertTrue(macs.allSatisfy {
            $0.method == "POST"
                && $0.body == ["id": "phone_test_1", "token": tokenAHex, "name": "Test iPhone"]
                && $0.sandbox == true
        })
        XCTAssertEqual(push.registration, PushRegistration(id: "phone_test_1", token: tokenAHex, sandbox: true))
        XCTAssertNil(push.statusMessage)
        XCTAssertNotNil(secrets.read(PushCenter.account))

        // The same token again: Macs that already have it are not told twice.
        await push.didRegister(token: tokenA)
        XCTAssertEqual(PushStub.seen("/api/push").count, 2)
    }

    func testAMacWithoutPushRevertsTurnOnAndSurfacesPlainMessage() async {
        PushStub.answer("/api/health", 200, #"{"ok":true,"host":"Studio","daemon":"connected","features":["approvals"]}"#)
        let (push, _, secrets) = center()
        var reported: String?
        push.onFailure = { reported = $0 }
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: tokenA)
        XCTAssertFalse(push.isOn)
        XCTAssertNil(push.registration)
        XCTAssertNil(secrets.read(PushCenter.account))
        XCTAssertTrue(PushStub.seen("/api/push").isEmpty)
        XCTAssertEqual(reported, "Update Diri on your Mac for notifications.")
        XCTAssertEqual(push.statusMessage, "Update Diri on your Mac for notifications.")
    }

    func testAPNsRegistrationFailureRevertsToggleAndReportsFailure() async {
        let (push, _, _) = center()
        var reported: String?
        push.onFailure = { reported = $0 }
        _ = await push.setOn(true, authorize: { true })
        XCTAssertTrue(push.isOn)
        push.didFailToRegister(URLError(.notConnectedToInternet))
        XCTAssertFalse(push.isOn)
        XCTAssertEqual(reported, "Couldn’t turn on notifications.")
        XCTAssertEqual(push.statusMessage, "Couldn’t turn on notifications.")
    }

    func testRefusedPermissionLeavesItOff() async {
        let (push, _, _) = center()
        let on = await push.setOn(true, authorize: { false })
        XCTAssertFalse(on)
        XCTAssertFalse(push.isOn)
        await push.didRegister(token: tokenA)
        XCTAssertTrue(PushStub.seen("/api/push").isEmpty)
    }

    func testARegistrationThatCannotBeSavedStillReachesTheMacs() async {
        let (push, _, secrets) = center()
        secrets.refuses = true
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: tokenA)
        XCTAssertEqual(push.registration?.id, "phone_test_1")
        XCTAssertEqual(PushStub.seen("/api/push").count, 1)
    }

    func testTurningOffRemovesThisPhoneFromTheMacsOnly() async {
        let (push, _, secrets) = center()
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: tokenA)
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
        XCTAssertEqual(delete.map(\.body), [["id": "phone_test_1"]])
        XCTAssertTrue(PushStub.allSeen().allSatisfy { !$0.url.path.hasPrefix("/v1/") })
        XCTAssertTrue(push.pendingCleanups.isEmpty)
    }

    func testAMacThatCannotBeReachedIsCleanedUpAtTheNextLaunch() async {
        let (push, model, secrets) = center()
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: tokenA)
        PushStub.failTransport("/api/push")
        _ = await push.setOn(false)
        await push.cleanupTask?.value
        XCTAssertEqual(push.pendingCleanups, [PushCleanup(id: "phone_test_1", macs: ["studio"])])
        XCTAssertNotNil(secrets.read(PushCenter.cleanupAccount))

        // Next launch, the Mac answers.
        PushStub.reset()
        let next = PushCenter(model: model, store: secrets, defaults: UserDefaults(suiteName: "push-tests-\(UUID().uuidString)")!, sandbox: true)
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
        await push.didRegister(token: tokenA)
        PushStub.answer("/api/push", 500)
        _ = await push.setOn(false)
        await push.cleanupTask?.value
        XCTAssertEqual(push.pendingCleanups, [PushCleanup(id: "phone_test_1", macs: ["studio"])])

        // The Mac refuses for good: cleanup is done.
        PushStub.answer("/api/push", 400)
        await push.cleanUp()
        XCTAssertTrue(push.pendingCleanups.isEmpty)
        XCTAssertTrue(PushCleanup.retryable(429))
        XCTAssertTrue(PushCleanup.retryable(408))
        XCTAssertFalse(PushCleanup.retryable(410))
    }

    func testFastOffOnToggleDuringAuthorizeDoesNotOverwriteNewerState() async {
        let (push, _, _) = center()
        let on = await push.setOn(true, authorize: {
            // User turned notifications off while permission sheet was up.
            _ = await push.setOn(false)
            return true
        })
        XCTAssertFalse(on)
        XCTAssertFalse(push.isOn)
    }

    func testAMacRegistrationThatLandsAfterTurningOffIsRemovedAgain() async {
        nonisolated(unsafe) let defaults = UserDefaults(suiteName: "push-tests-\(UUID().uuidString)")!
        let (push, _, _) = center(defaults: defaults)
        _ = await push.setOn(true, authorize: { true })
        // Turned off while the Mac's POST is in flight.
        PushStub.before("/api/push") { defaults.set(false, forKey: PushCenter.wantedKey) }
        await push.didRegister(token: tokenA)
        await push.cleanupTask?.value
        XCTAssertEqual(PushStub.seen("/api/push").map(\.method), ["POST", "DELETE"])
        XCTAssertEqual(PushStub.seen("/api/push").last?.body, ["id": "phone_test_1"])
        XCTAssertTrue(push.toldMacs.isEmpty)
        XCTAssertTrue(push.pendingCleanups.isEmpty)
    }

    func testCleanupsQueuedWhileAPassRunsAreNotLost() async {
        let (push, _, _) = center()
        PushStub.failTransport("/api/push")
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: tokenA)
        _ = await push.setOn(false) // queues phone_test_1 and starts a pass
        _ = await push.setOn(true, authorize: { true })
        await push.didRegister(token: tokenB)
        _ = await push.setOn(false) // queues phone_test_2 while the first pass may still run
        await push.cleanupTask?.value
        XCTAssertEqual(Set(push.pendingCleanups.map(\.id)), ["phone_test_1", "phone_test_2"])
        XCTAssertTrue(push.pendingCleanups.allSatisfy { $0.macs == ["studio"] })
    }

    func testAMacThatMissedTheRegistrationIsToldAfterItsNextHealthCheck() async {
        let (push, model, _) = center()
        _ = await push.setOn(true, authorize: { true })
        PushStub.answer("/api/push", 503)
        await push.didRegister(token: tokenA)
        XCTAssertEqual(PushStub.seen("/api/push").count, 1)
        XCTAssertTrue(push.toldMacs.isEmpty)
        XCTAssertEqual(push.statusMessage, "Couldn’t reach your Mac")

        PushStub.answer("/api/push", 200)
        // What onProbed starts after a successful health check.
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            await model.reprobe()
            await push.tellMacs(reachableOnly: true)
            if push.toldMacs.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        } while push.toldMacs.isEmpty && ContinuousClock.now < deadline
        XCTAssertEqual(push.toldMacs, ["studio"])
        XCTAssertNil(push.statusMessage)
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

    func testRemoteTerminalIdsAndVersionedApprovalsPassThroughForDeny() async throws {
        XCTAssertTrue(SessionLink.isSessionID("r:0123456789ab"))
        XCTAssertEqual(URL(string: "diri://session/r:0123456789ab").flatMap(SessionLink.id(from:)), "r:0123456789ab")
        XCTAssertFalse(SessionLink.isSessionID("r 1"))
        XCTAssertFalse(SessionLink.isSessionID(String(repeating: "a", count: 129)))

        let (push, _, _) = center()
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "r:0123456789ab", "approval_id": "codex-1@3"]))
        XCTAssertEqual(payload.approvalID, "codex-1@3")
        // Blind allow is ignored; deny answers the approval.
        await push.handle(action: "allow", payload: payload)
        XCTAssertTrue(PushStub.seen("/api/session/r:0123456789ab/approval").isEmpty)
        await push.handle(action: "deny", payload: payload)
        let answers = PushStub.seen("/api/session/r:0123456789ab/approval")
        XCTAssertEqual(answers.map(\.body), [["id": "codex-1@3", "decision": "deny"]])
    }

    // MARK: - Answering (Parallel Multi-Mac)

    func testDenyAnswersTheApproval() async throws {
        let (push, _, _) = center()
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "s_migrate", "approval_id": "ap_1"]))
        await push.handle(action: "deny", payload: payload)
        let answers = PushStub.seen("/api/session/s_migrate/approval")
        XCTAssertEqual(answers.map(\.method), ["POST"])
        XCTAssertEqual(answers.map(\.body), [["id": "ap_1", "decision": "deny"]])
        XCTAssertEqual(answers.first?.url.host, "studio")
    }

    func testSlowSleepingFirstMacDoesNotBlockFastSecondMac() async throws {
        let second = DiriClient.Endpoint(baseURL: URL(string: "http://forge:7380")!, token: "t2")
        let (push, _, _) = center(gateways: [Gateway(id: "studio", name: "Studio", endpoint: mac), Gateway(id: "forge", name: "forge", endpoint: second)])
        PushStub.delay("studio", seconds: 3.0)
        PushStub.answer("studio:approval", 404, #"{"error":"no such session"}"#)
        PushStub.answer("forge:approval", 200, "{}")

        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "s_fast", "approval_id": "ap_1"]))
        let started = ContinuousClock.now
        let answered = await push.answer(.deny, payload)
        let elapsed = ContinuousClock.now - started
        XCTAssertTrue(answered)
        XCTAssertLessThan(elapsed, .seconds(1.5), "parallel lookup must not wait for sleeping first Mac")
    }

    func testAnAnsweredPromptStopsOnConflict() async throws {
        let second = DiriClient.Endpoint(baseURL: URL(string: "http://forge:7380")!, token: "t2")
        let (push, _, _) = center(gateways: [Gateway(id: "studio", name: "Studio", endpoint: mac), Gateway(id: "forge", name: "forge", endpoint: second)])
        PushStub.answer("studio:approval", 409, #"{"error":"already answered"}"#)
        PushStub.delay("forge", seconds: 3.0)
        PushStub.answer("forge:approval", 200, "{}")
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_APPROVAL"], "session_id": "s_1", "approval_id": "ap_1"]))
        let started = ContinuousClock.now
        let answered = await push.answer(.deny, payload)
        XCTAssertFalse(answered)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1.5))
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

    func testTappingOpensTheSessionAndBumpsOpenNonce() async throws {
        let (push, model, _) = center()
        let payload = try XCTUnwrap(PushPayload(userInfo: ["aps": ["category": "DIRI_SESSION"], "session_id": "s_migrate"]))
        let before = model.sessionOpenNonce
        await push.handle(action: UNNotificationDefaultActionIdentifier, payload: payload)
        XCTAssertEqual(model.selectedSessionID, "s_migrate")
        XCTAssertEqual(model.sessionOpenNonce, before + 1)
        XCTAssertTrue(PushStub.seen("/api/session/s_migrate/approval").isEmpty)
        // Tapping again for an already-selected session still bumps the nonce so the sidebar dismisses.
        await push.handle(action: UNNotificationDefaultActionIdentifier, payload: payload)
        XCTAssertEqual(model.sessionOpenNonce, before + 2)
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
