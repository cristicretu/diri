import Foundation
import UIKit
import UserNotifications

/// What a notification from a Mac carries: the session it is about and, for a
/// permission prompt, the approval it can answer.
struct PushPayload: Equatable, Sendable {
    enum Kind: String, Sendable {
        case approval = "DIRI_APPROVAL"
        case session = "DIRI_SESSION"
    }

    var kind: Kind
    var sessionID: String
    var approvalID: String?

    init?(userInfo: [AnyHashable: Any]) {
        guard let sessionID = userInfo["session_id"] as? String, SessionLink.isSessionID(sessionID) else { return nil }
        let category = (userInfo["aps"] as? [String: Any])?["category"] as? String
        let approval = (userInfo["approval_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        self.sessionID = sessionID
        approvalID = category == Kind.approval.rawValue ? approval : nil
        kind = approvalID == nil ? .session : .approval
    }
}

enum PushAction {
    static let allow = "allow"
    static let deny = "deny"

    static func decision(for identifier: String) -> ApprovalDecision? {
        switch identifier {
        case allow: .allow
        case deny: .deny
        default: nil
        }
    }

    static var categories: Set<UNNotificationCategory> {
        let allow = UNNotificationAction(identifier: allow, title: "Allow once", options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: deny, title: "Deny", options: [.destructive, .authenticationRequired])
        return [
            UNNotificationCategory(identifier: PushPayload.Kind.approval.rawValue, actions: [allow, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: PushPayload.Kind.session.rawValue, actions: [], intentIdentifiers: []),
        ]
    }
}

/// This phone's entry at the relay: the Macs send to `pushID` with `secret`,
/// and only the relay knows the device token behind it.
struct PushRegistration: Codable, Equatable, Sendable {
    var pushID: String
    var secret: String
    var token: String
    var env: String
}

/// A registration that was turned off but not yet removed everywhere; retried at each launch.
struct PushCleanup: Codable, Equatable, Sendable {
    var pushID: String
    var secret: String
    var relay: Bool
    var macs: [String]

    var done: Bool { !relay && macs.isEmpty }

    /// A status after which the registration may still exist and removing it is worth trying again.
    static func retryable(_ status: Int) -> Bool { status == 0 || status == 408 || status == 429 || status >= 500 }
}

/// The relay that holds the Apple push key and forwards a Mac's notifications.
struct PushRelay: Sendable {
    static let defaultBase = URL(string: "https://push.diri.sh")!

    var base: URL
    var configuration: URLSessionConfiguration?

    /// `-pushRelay <url>` points tests and the simulator at a local relay.
    static func base(arguments: [String] = CommandLine.arguments) -> URL {
        guard let index = arguments.firstIndex(of: "-pushRelay"), index + 1 < arguments.count,
              let url = URL(string: arguments[index + 1]), url.scheme != nil
        else { return defaultBase }
        return url
    }

    /// Debug builds get tokens from Apple's sandbox; TestFlight and the App Store from production.
    static func environment(debug: Bool) -> String { debug ? "sandbox" : "production" }

    static var currentEnvironment: String {
        #if DEBUG
        environment(debug: true)
        #else
        environment(debug: false)
        #endif
    }

    static func hex(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    func registerRequest(token: String, env: String) throws -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent("v1/devices"))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["token": token, "env": env])
        return request
    }

    func deleteRequest(pushID: String, secret: String) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent("v1/devices").appendingPathComponent(pushID))
        request.httpMethod = "DELETE"
        request.timeoutInterval = 15
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Removes this phone from the relay. Throws when it may still be there: the relay could not
    /// be reached or answered with a status worth retrying (408, 429, 5xx).
    func unregister(pushID: String, secret: String) async throws {
        let session = URLSession(configuration: configuration ?? .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(for: deleteRequest(pushID: pushID, secret: secret))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if PushCleanup.retryable(status) { throw DiriClient.Failure.http(status, "") }
    }

    func register(token: String, env: String) async throws -> PushRegistration {
        struct Answer: Decodable {
            var push_id: String
            var secret: String
        }
        let session = URLSession(configuration: configuration ?? .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: try registerRequest(token: token, env: env))
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw DiriClient.Failure.http((response as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data), !answer.push_id.isEmpty, !answer.secret.isEmpty else {
            throw DiriClient.Failure.malformed
        }
        return PushRegistration(pushID: answer.push_id, secret: answer.secret, token: token, env: env)
    }
}

extension DiriClient {
    func registerPush(_ registration: PushRegistration, name: String) async throws {
        _ = try await send(try request("/api/push", method: "POST",
                                       body: ["push_id": registration.pushID, "secret": registration.secret, "name": name]))
    }

    func unregisterPush(pushID: String) async throws {
        _ = try await send(try request("/api/push", method: "DELETE", body: ["push_id": pushID]))
    }
}

/// Notifications when a session needs you: the opt-in, registering this phone
/// with the relay and every paired Mac, and answering from the notification.
@MainActor
final class PushCenter: NSObject, UNUserNotificationCenterDelegate {
    static let account = "push-registration"
    static let cleanupAccount = "push-cleanup"
    static let wantedKey = "notifyWhenSessionNeedsYou"

    private let model: AppModel
    private let store: SecretStore
    private let defaults: UserDefaults
    private let relay: PushRelay
    private let env: String
    var deviceName = UIDevice.current.name
    var answerTimeout: Duration = .seconds(20)
    /// Asks the system to register for remote notifications; replaced in tests.
    var registerWithSystem: () -> Void = { UIApplication.shared.registerForRemoteNotifications() }
    var unregisterWithSystem: () -> Void = { UIApplication.shared.unregisterForRemoteNotifications() }
    private(set) var registration: PushRegistration?
    /// The Macs told since the app last came to the foreground. A Mac forgets every phone when its
    /// phone access changes, so each successful health check tells the rest again, once per foreground.
    private(set) var toldMacs: Set<String> = []
    /// The latest cleanup pass; passes run one at a time, each after the one before. Tests wait on it.
    private(set) var cleanupTask: Task<Void, Never>?
    /// Bumped on every turn on or off, so a relay registration that returns after a change is not kept.
    private(set) var generation = 0
    /// Registers with the relay; replaced in tests.
    lazy var registerWithRelay: (String, String) async throws -> PushRegistration = { [relay] token, env in
        try await relay.register(token: token, env: env)
    }

    init(model: AppModel, store: SecretStore = KeychainSecretStore(), defaults: UserDefaults = .standard,
         relay: PushRelay = PushRelay(base: PushRelay.base()), env: String = PushRelay.currentEnvironment) {
        self.model = model
        self.store = store
        self.defaults = defaults
        self.relay = relay
        self.env = env
        registration = store.read(Self.account).flatMap { try? JSONDecoder().decode(PushRegistration.self, from: $0) }
        super.init()
        model.push = self
        model.onGatewaysChanged = { [weak self] in
            guard let self, isOn else { return }
            toldMacs = []
            Task { await self.tellMacs() }
        }
        model.onForeground = { [weak self] in self?.toldMacs = [] }
        model.onProbed = { [weak self] in
            guard let self, isOn, registration != nil else { return }
            Task { await self.tellMacs(reachableOnly: true) }
        }
        model.willForget = { [weak self] client in
            guard let self, let id = registration?.pushID else { return }
            Task { try? await client.unregisterPush(pushID: id) }
        }
    }

    var isOn: Bool { defaults.bool(forKey: Self.wantedKey) }

    /// At launch: the categories, and a fresh token when notifications are on.
    func start(center: UNUserNotificationCenter = .current()) {
        center.delegate = self
        center.setNotificationCategories(PushAction.categories)
        if isOn { registerWithSystem() }
        if !pendingCleanups.isEmpty { scheduleCleanup() }
    }

    /// Turns notifications on or off. Off when the person did not allow them.
    func setOn(_ on: Bool, authorize: () async -> Bool = PushCenter.authorize) async -> Bool {
        generation += 1
        guard on else {
            // Off on this phone first, before any network wait the system could suspend.
            defaults.set(false, forKey: Self.wantedKey)
            unregisterWithSystem()
            let old = registration
            store.write(Self.account, nil)
            registration = nil
            toldMacs = []
            if let old { enqueueCleanup(PushCleanup(pushID: old.pushID, secret: old.secret, relay: true, macs: model.gatewayIDs)) }
            return false
        }
        guard await authorize() else { return false }
        defaults.set(true, forKey: Self.wantedKey)
        registerWithSystem()
        return true
    }

    static func authorize() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    /// Apple gave this phone a token: register it with the relay when it is
    /// new, then hand the relay's id to every paired Mac. A failure is tried
    /// again at the next launch.
    func didRegister(token: Data) async {
        guard isOn else { return }
        let hex = PushRelay.hex(token)
        if registration?.token != hex || registration?.env != env {
            let started = generation
            guard let fresh = try? await registerWithRelay(hex, env) else { return }
            // Turned off (or off and on again) while the relay answered: that registration is not wanted.
            guard generation == started, isOn else {
                enqueueCleanup(PushCleanup(pushID: fresh.pushID, secret: fresh.secret, relay: true, macs: []))
                return
            }
            // Kept for this launch even if it cannot be saved; the next launch registers again.
            if let data = try? JSONEncoder().encode(fresh) { store.write(Self.account, data) }
            registration = fresh
            toldMacs = []
        }
        await tellMacs()
    }

    /// Only Macs whose health lists "push" are told; an older one would refuse the route.
    /// A Mac that missed it is told after its next successful health check.
    func tellMacs(reachableOnly: Bool = false) async {
        guard let registration else { return }
        for (id, client) in await model.gatewayClients(with: "push", reachableOnly: reachableOnly) where !toldMacs.contains(id) {
            // Turned off (or replaced) while waiting for this Mac: don't register a dead id.
            guard isActive(registration) else { return }
            let told = (try? await client.registerPush(registration, name: deviceName)) != nil
            // Turned off while the POST was in flight: it may have landed after the cleanup, so remove it again.
            guard isActive(registration) else {
                enqueueMacCleanup(registration, gateway: id)
                return
            }
            if told { toldMacs.insert(id) }
        }
    }

    private func isActive(_ registration: PushRegistration) -> Bool {
        isOn && self.registration?.pushID == registration.pushID
    }

    // MARK: - Turning off

    var pendingCleanups: [PushCleanup] {
        get { store.read(Self.cleanupAccount).flatMap { try? JSONDecoder().decode([PushCleanup].self, from: $0) } ?? [] }
        set { store.write(Self.cleanupAccount, newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue)) }
    }

    /// Adds one Mac to the cleanup for this registration, keeping whatever is already queued for it.
    private func enqueueMacCleanup(_ registration: PushRegistration, gateway: String) {
        var item = pendingCleanups.first { $0.pushID == registration.pushID }
            ?? PushCleanup(pushID: registration.pushID, secret: registration.secret, relay: false, macs: [])
        if !item.macs.contains(gateway) { item.macs.append(gateway) }
        enqueueCleanup(item)
    }

    private func enqueueCleanup(_ item: PushCleanup) {
        var pending = pendingCleanups.filter { $0.pushID != item.pushID }
        pending.append(item)
        pendingCleanups = Array(pending.suffix(8))
        scheduleCleanup()
    }

    /// Runs a cleanup pass after any pass already running, so two never edit the queue at once.
    private func scheduleCleanup() {
        let previous = cleanupTask
        cleanupTask = Task {
            await previous?.value
            await cleanUp()
        }
    }

    /// Removes turned-off registrations from the relay and the Macs. What may still be there
    /// (no answer, or 408, 429, 5xx) is kept and tried again at the next launch.
    func cleanUp() async {
        for var item in pendingCleanups {
            if item.relay, (try? await relay.unregister(pushID: item.pushID, secret: item.secret)) != nil { item.relay = false }
            var macs: [String] = []
            for id in item.macs {
                guard let client = model.client(forGateway: id) else { continue } // forgotten since
                do {
                    try await client.unregisterPush(pushID: item.pushID)
                } catch let DiriClient.Failure.http(status, _) where PushCleanup.retryable(status) {
                    macs.append(id)
                } catch DiriClient.Failure.http, DiriClient.Failure.conflict, DiriClient.Failure.unauthorized, DiriClient.Failure.malformed {
                    // The Mac answered for good: nothing left to remove there.
                } catch {
                    macs.append(id)
                }
            }
            item.macs = macs
            // Merged by push id into the queue as it is now: entries added during this pass stay.
            var pending = pendingCleanups
            if let index = pending.firstIndex(where: { $0.pushID == item.pushID }) {
                if item.done { pending.remove(at: index) } else { pending[index] = item }
            }
            pendingCleanups = pending
        }
    }

    // MARK: - Answering

    /// Opens the session the notification is about.
    func open(_ payload: PushPayload) {
        model.selectedSessionID = payload.sessionID
    }

    /// Allows or denies from the notification, on the Mac that has the session.
    @discardableResult
    func answer(_ decision: ApprovalDecision, _ payload: PushPayload) async -> Bool {
        guard let approval = payload.approvalID else { return false }
        let clients = model.clients(trying: payload.sessionID)
        let timeout = answerTimeout
        let answered = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for client in clients {
                    do {
                        try await client.decide(decision, approval: approval, sessionID: payload.sessionID)
                        return true
                    } catch DiriClient.Failure.conflict {
                        return false // already answered on the Mac
                    } catch {
                        continue // not this Mac, or it did not answer
                    }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if answered { Task { await model.refreshOwner(of: payload.sessionID) } }
        return answered
    }

    func presentation(for payload: PushPayload?, appActive: Bool) -> UNNotificationPresentationOptions {
        if appActive, let payload, payload.sessionID == model.selectedSessionID { return [] }
        return [.banner, .list, .sound]
    }

    func handle(action: String, payload: PushPayload) async {
        if let decision = PushAction.decision(for: action) {
            await answer(decision, payload)
        } else if action == UNNotificationDefaultActionIdentifier {
            open(payload)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let payload = PushPayload(userInfo: notification.request.content.userInfo)
        return await MainActor.run {
            presentation(for: payload, appActive: UIApplication.shared.applicationState == .active)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let payload = PushPayload(userInfo: response.notification.request.content.userInfo) else { return }
        let action = response.actionIdentifier
        await handle(action: action, payload: payload)
    }
}

/// Receives the device token and owns the push center for the app's lifetime.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()
    private(set) lazy var push = PushCenter(model: model)

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        push.start()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await push.didRegister(token: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        #if DEBUG
        // A simulator build is not signed for push; `-pushToken <hex>` stands in for Apple's token.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "-pushToken"), index + 1 < arguments.count,
           let token = Data(hexString: arguments[index + 1]) {
            Task { await push.didRegister(token: token) }
        }
        #endif
    }
}

extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2), !hexString.isEmpty else { return nil }
        var bytes: [UInt8] = []
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
