import Foundation
import UIKit
import UserNotifications

/// What a notification from a Mac carries: the session it is about and, for a
/// permission prompt, the approval id (used for safe Deny from the lock screen).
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
    static let deny = "deny"

    /// Only Deny is offered from the notification itself: because notifications intentionally
    /// omit the command text for privacy, approving always opens the session first so the user
    /// sees the exact command before allowing it.
    static func decision(for identifier: String) -> ApprovalDecision? {
        switch identifier {
        case deny: .deny
        default: nil
        }
    }

    static var categories: Set<UNNotificationCategory> {
        let deny = UNNotificationAction(identifier: deny, title: "Deny", options: [.destructive, .authenticationRequired])
        return [
            UNNotificationCategory(identifier: PushPayload.Kind.approval.rawValue, actions: [deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: PushPayload.Kind.session.rawValue, actions: [], intentIdentifiers: []),
        ]
    }
}

/// This phone's local APNs token, registered directly with each paired Mac (no cloud DB).
struct PushRegistration: Codable, Equatable, Sendable {
    var id: String
    var token: String
    var sandbox: Bool

    static let tokenHexLength = 64

    /// Debug builds get tokens from Apple's sandbox; TestFlight and the App Store from production.
    static func sandboxEnvironment(debug: Bool) -> Bool { debug }

    static var currentSandbox: Bool {
        #if DEBUG
        sandboxEnvironment(debug: true)
        #else
        sandboxEnvironment(debug: false)
        #endif
    }

    static func hex(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    static func makeID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

/// A registration that was turned off but not yet removed from every Mac; retried at each launch.
struct PushCleanup: Codable, Equatable, Sendable {
    var id: String
    var macs: [String]

    var done: Bool { macs.isEmpty }

    /// A status after which the registration may still exist and removing it is worth trying again.
    static func retryable(_ status: Int) -> Bool { status == 0 || status == 408 || status == 429 || status >= 500 }
}

extension DiriClient {
    func registerPush(_ registration: PushRegistration, name: String) async throws {
        _ = try await send(try request("/api/push", method: "POST",
                                       body: ["id": registration.id, "token": registration.token,
                                              "sandbox": registration.sandbox, "name": name]))
    }

    func unregisterPush(id: String) async throws {
        _ = try await send(try request("/api/push", method: "DELETE", body: ["id": id]))
    }
}

/// Notifications when a session needs you: the opt-in, registering this phone's
/// APNs token directly with every paired Mac, and opening or denying from the notification.
@MainActor
final class PushCenter: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let account = "push-registration-v2"
    nonisolated static let cleanupAccount = "push-cleanup-v2"
    nonisolated static let wantedKey = "notifyWhenSessionNeedsYou"

    private let model: AppModel
    private let store: SecretStore
    private let defaults: UserDefaults
    private let sandbox: Bool
    var deviceName = UIDevice.current.name
    var answerTimeout: Duration = .seconds(20)
    var idGenerator: () -> String = PushRegistration.makeID
    /// Asks the system to register for remote notifications; replaced in tests.
    var registerWithSystem: () -> Void = { UIApplication.shared.registerForRemoteNotifications() }
    var unregisterWithSystem: () -> Void = { UIApplication.shared.unregisterForRemoteNotifications() }
    /// Called when an explicit user turn-on fails asynchronously (APNs failure or unsupported Mac).
    var onFailure: ((String) -> Void)?

    private(set) var registration: PushRegistration?
    /// Shown only when notifications aren't working or are waiting on a Mac; nil when healthy.
    private(set) var statusMessage: String?
    /// The Macs told since the app last came to the foreground. A Mac forgets every phone when its
    /// phone access changes, so each successful health check tells the rest again, once per foreground.
    private(set) var toldMacs: Set<String> = []
    /// The latest cleanup pass; passes run one at a time, each after the one before. Tests wait on it.
    private(set) var cleanupTask: Task<Void, Never>?
    /// Bumped on every turn on or off, so stale in-flight callbacks are ignored.
    private(set) var generation = 0
    /// True between an explicit `setOn(true)` and the first Mac accepting registration.
    private var awaitingTurnOn = false

    init(model: AppModel, store: SecretStore = KeychainSecretStore(), defaults: UserDefaults = .standard,
         sandbox: Bool = PushRegistration.currentSandbox) {
        self.model = model
        self.store = store
        self.defaults = defaults
        self.sandbox = sandbox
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
            guard let self, let id = registration?.id else { return }
            Task { try? await client.unregisterPush(id: id) }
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
        let started = generation
        statusMessage = nil
        guard on else {
            // Off on this phone first, before any network wait the system could suspend.
            awaitingTurnOn = false
            defaults.set(false, forKey: Self.wantedKey)
            unregisterWithSystem()
            let old = registration
            store.write(Self.account, nil)
            registration = nil
            toldMacs = []
            if let old, !model.gatewayIDs.isEmpty {
                enqueueCleanup(PushCleanup(id: old.id, macs: model.gatewayIDs))
            }
            return false
        }
        guard await authorize() else { return false }
        // Another toggle happened while waiting on the system permission prompt.
        guard generation == started else { return isOn }
        defaults.set(true, forKey: Self.wantedKey)
        awaitingTurnOn = true
        registerWithSystem()
        return true
    }

    static func authorize() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    /// Apple gave this phone an APNs device token: store it locally and hand it directly
    /// to every paired Mac. Zero cloud registration.
    func didRegister(token: Data) async {
        let started = generation
        guard isOn else { return }
        let hex = PushRegistration.hex(token)
        guard hex.count == PushRegistration.tokenHexLength else {
            if awaitingTurnOn || registration == nil {
                revertTurnOn("Couldn’t turn on notifications.")
            }
            return
        }
        if registration?.token != hex || registration?.sandbox != sandbox {
            let id = registration?.id ?? idGenerator()
            let fresh = PushRegistration(id: id, token: hex, sandbox: sandbox)
            guard generation == started, isOn else { return }
            if let data = try? JSONEncoder().encode(fresh) { store.write(Self.account, data) }
            registration = fresh
            toldMacs = []
        }
        await tellMacs(generation: started)
    }

    /// Apple could not issue a device token (missing entitlement, simulator, or APNs failure).
    /// Reverts the toggle if notifications have never registered so it is never left silently broken.
    func didFailToRegister(_ error: Error) {
        guard isOn else { return }
        if registration == nil || awaitingTurnOn {
            revertTurnOn("Couldn’t turn on notifications.")
        }
    }

    private func revertTurnOn(_ message: String) {
        generation += 1
        awaitingTurnOn = false
        defaults.set(false, forKey: Self.wantedKey)
        store.write(Self.account, nil)
        registration = nil
        toldMacs = []
        statusMessage = message
        onFailure?(message)
    }

    /// Only Macs whose health lists "push" are told; an older one would refuse the route.
    /// A Mac that missed it is told after its next successful health check.
    func tellMacs(reachableOnly: Bool = false, generation expectedGeneration: Int? = nil) async {
        guard let registration, isActive(registration, generation: expectedGeneration) else { return }
        let clients = await model.gatewayClients(with: "push", reachableOnly: reachableOnly)
        for (id, client) in clients where !toldMacs.contains(id) {
            // Turned off (or replaced) while waiting for this Mac: don't register a stale id.
            guard isActive(registration, generation: expectedGeneration) else { return }
            let told = (try? await client.registerPush(registration, name: deviceName)) != nil
            // Turned off while the POST was in flight: it may have landed after cleanup, so remove it again.
            guard isActive(registration, generation: expectedGeneration) else {
                enqueueMacCleanup(registration.id, gateway: id)
                return
            }
            if told {
                toldMacs.insert(id)
                statusMessage = nil
                awaitingTurnOn = false
            }
        }
        guard isActive(registration, generation: expectedGeneration) else { return }
        if !toldMacs.isEmpty {
            statusMessage = nil
            awaitingTurnOn = false
            return
        }
        if awaitingTurnOn && !reachableOnly {
            if model.gateways.isEmpty {
                statusMessage = "Connect a Mac to get notifications"
            } else if clients.isEmpty && model.hasAnsweredGatewayWithout("push") {
                revertTurnOn("Update Diri on your Mac for notifications.")
            } else if clients.isEmpty {
                statusMessage = "Waiting for your Mac"
            } else {
                statusMessage = "Couldn’t reach your Mac"
            }
        }
    }

    private func isActive(_ registration: PushRegistration, generation expected: Int?) -> Bool {
        guard isOn, self.registration?.id == registration.id, self.registration?.token == registration.token else { return false }
        if let expected, self.generation != expected { return false }
        return true
    }

    // MARK: - Turning off

    var pendingCleanups: [PushCleanup] {
        get { store.read(Self.cleanupAccount).flatMap { try? JSONDecoder().decode([PushCleanup].self, from: $0) } ?? [] }
        set { store.write(Self.cleanupAccount, newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue)) }
    }

    /// Adds one Mac to the cleanup for this id, keeping whatever is already queued for it.
    private func enqueueMacCleanup(_ id: String, gateway: String) {
        var item = pendingCleanups.first { $0.id == id } ?? PushCleanup(id: id, macs: [])
        if !item.macs.contains(gateway) { item.macs.append(gateway) }
        enqueueCleanup(item)
    }

    private func enqueueCleanup(_ item: PushCleanup) {
        var pending = pendingCleanups.filter { $0.id != item.id }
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

    /// Removes turned-off registrations from the Macs. What may still be there
    /// (no answer, or 408, 429, 5xx) is kept and tried again at the next launch.
    func cleanUp() async {
        for var item in pendingCleanups {
            var macs: [String] = []
            for macID in item.macs {
                guard let client = model.client(forGateway: macID) else { continue } // forgotten since
                do {
                    try await client.unregisterPush(id: item.id)
                } catch let DiriClient.Failure.http(status, _) where PushCleanup.retryable(status) {
                    macs.append(macID)
                } catch DiriClient.Failure.http, DiriClient.Failure.conflict, DiriClient.Failure.unauthorized, DiriClient.Failure.malformed {
                    // The Mac answered for good: nothing left to remove there.
                } catch {
                    macs.append(macID)
                }
            }
            item.macs = macs
            // Merged by id into the queue as it is now: entries added during this pass stay.
            var pending = pendingCleanups
            if let index = pending.firstIndex(where: { $0.id == item.id }) {
                if item.done { pending.remove(at: index) } else { pending[index] = item }
            }
            pendingCleanups = pending
        }
    }

    // MARK: - Answering

    /// Opens the session the notification is about, even if it is already selected behind the sidebar.
    func open(_ payload: PushPayload) {
        model.openSession(payload.sessionID)
    }

    private enum AnswerOutcome: Sendable {
        case answered
        case conflict
        case missed
        case timedOut
    }

    /// Answers an approval action from the notification across all paired Macs in parallel so
    /// a sleeping or offline Mac never blocks reaching an online Mac.
    @discardableResult
    func answer(_ decision: ApprovalDecision, _ payload: PushPayload) async -> Bool {
        guard let approval = payload.approvalID else { return false }
        let clients = model.clients(trying: payload.sessionID)
        guard !clients.isEmpty else { return false }
        let timeout = answerTimeout
        let sessionID = payload.sessionID
        let answered = await withTaskGroup(of: AnswerOutcome.self) { group in
            for client in clients {
                group.addTask {
                    do {
                        try await client.decide(decision, approval: approval, sessionID: sessionID)
                        return .answered
                    } catch DiriClient.Failure.conflict {
                        return .conflict
                    } catch {
                        return .missed
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .timedOut
            }
            var remainingMacs = clients.count
            while remainingMacs > 0, let outcome = await group.next() {
                switch outcome {
                case .answered:
                    group.cancelAll()
                    return true
                case .conflict, .timedOut:
                    group.cancelAll()
                    return false
                case .missed:
                    remainingMacs -= 1
                }
            }
            group.cancelAll()
            return false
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
        // A simulator build is not signed for push; `-pushToken <64-hex>` stands in for Apple's token.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "-pushToken"), index + 1 < arguments.count,
           let token = Data(hexString: arguments[index + 1]) {
            Task { await push.didRegister(token: token) }
            return
        }
        #endif
        push.didFailToRegister(error)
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
