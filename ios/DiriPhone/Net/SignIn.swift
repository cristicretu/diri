import AuthenticationServices
import UIKit

/// A page that signs a command-line tool in, and where the tool waits for the
/// browser to come back.
struct SignInPage: Equatable {
    /// `http://localhost:<port>/<path>` on the Mac, with the `state` the page
    /// has to bring back.
    struct Return: Equatable, Sendable {
        var port: Int
        var path: String
        var state: String?

        /// Whether a request head is the browser coming back.
        func matches(_ head: Data) -> Bool {
            guard let line = String(data: head, encoding: .utf8)?.components(separatedBy: "\r\n").first else { return false }
            let words = line.split(separator: " ")
            guard words.count == 3, words[0] == "GET" || words[0] == "POST",
                  let parts = URLComponents(string: "http://localhost\(words[1])"), Self.path(parts) == path else { return false }
            guard words[0] == "GET", let state else { return true }
            // An error page may leave it out; the tool decides what that means.
            let given = parts.queryItems?.first { $0.name == "state" }?.value
            return given == nil || given == state
        }

        fileprivate static func path(_ parts: URLComponents) -> String { parts.path.isEmpty ? "/" : parts.path }
    }

    var url: URL
    var comesBack: Return?

    /// The site's name, as people know it: "npmjs.com".
    var site: String {
        let host = url.host ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Nil when the page is not for signing in.
    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), !Self.isLoopback(host),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        self.url = url
        for item in parts.queryItems ?? [] {
            guard let value = item.value, let back = URLComponents(string: value), back.scheme?.lowercased() == "http",
                  let host = back.host?.lowercased(), Self.isLoopback(host) else { continue }
            let state = parts.queryItems?.first { $0.name == "state" }?.value
            comesBack = Return(port: back.port ?? 80, path: Return.path(back), state: state)
            return
        }
        let words = Set(url.path.lowercased().split(separator: "/").map(String.init))
        let known: Set = ["login", "signin", "sign-in", "oauth", "oauth2", "authorize", "device", "activate", "sso"]
        guard scheme == "https", !words.isDisjoint(with: known) else { return nil }
    }

    private static func isLoopback(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }
}

/// Signs in with Safari's own cookies and passwords over the app, and hands
/// the answer to the tool on the Mac.
///
/// The browser goes to `localhost`, which on this iPhone is this iPhone: a
/// relay listens there on the tool's port for as long as the page is open.
@MainActor
final class SignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static var current: SignIn?

    private let page: SignInPage
    private let window: UIWindow
    private var relay: PreviewRelay?
    private var browser: ASWebAuthenticationSession?
    private var task = UIBackgroundTaskIdentifier.invalid
    private var problem: String?

    static func open(_ page: SignInPage, sessionID: String, client: DiriClient, handsBack: Bool, over window: UIWindow) {
        guard current == nil else { return }
        let flow = SignIn(page, window)
        current = flow
        Task { await flow.start(sessionID: sessionID, client: client, handsBack: handsBack) }
    }

    private init(_ page: SignInPage, _ window: UIWindow) {
        self.page = page
        self.window = window
    }

    private func start(sessionID: String, client: DiriClient, handsBack: Bool) async {
        if handsBack, let back = page.comesBack {
            let relay = PreviewRelay(client: client, sessionID: sessionID, waitingFor: back)
            relay.onTrouble = { [weak self] trouble in
                self?.end(trouble == .unreachable ? "Your Mac isn’t answering." : "Your Mac is no longer waiting for this sign-in. Start it again.")
            }
            relay.onAnswered = { [weak self] in self?.end(nil) }
            // Only the same port will do: it is part of the address the site sends the browser to.
            guard await relay.start([back.port])[back.port] == "localhost:\(back.port)" else {
                relay.stop()
                return end("Port \(back.port) is in use on this \(Device.name). Close the app that uses it, then start the sign-in again.")
            }
            self.relay = relay
            NotificationCenter.default.addObserver(self, selector: #selector(wentAway), name: UIApplication.didEnterBackgroundNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(cameBack), name: UIApplication.willEnterForegroundNotification, object: nil)
        }
        let browser = ASWebAuthenticationSession(url: page.url, callbackURLScheme: "diri-sign-in") { [weak self] _, _ in
            Task { @MainActor in self?.closed() }
        }
        browser.presentationContextProvider = self
        self.browser = browser
        if !browser.start() { end("This page didn’t open.") }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    /// A code from Messages or an authenticator app: keep listening meanwhile.
    @objc private func wentAway() {
        task = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endTask() }
    }

    @objc private func cameBack() {
        endTask()
        relay?.revive()
    }

    private func endTask() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }

    private func end(_ sentence: String?) {
        guard Self.current === self else { return }
        problem = sentence
        if let browser { browser.cancel() }
        closed()
    }

    private func closed() {
        guard Self.current === self else { return }
        Self.current = nil
        NotificationCenter.default.removeObserver(self)
        relay?.stop()
        endTask()
        guard let problem else { return }
        let alert = UIAlertController(title: "Couldn’t finish signing in", message: problem, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        window.rootViewController?.top.present(alert, animated: true)
    }
}

/// Where a link from a session goes: its own web server, a sign-in, or Safari.
@MainActor
enum LinkOpener {
    static func open(_ url: URL, sessionID: String, model: AppModel, from view: UIView?) {
        guard let window = view?.window, let client = model.client(for: sessionID) else {
            UIApplication.shared.open(url)
            return
        }
        if let local = FileLinkParser.parseLocalhostURL(url) {
            let server = PreviewServer(port: local.port, title: "localhost:\(local.port)", everywhere: false)
            window.rootViewController?.top.present(
                PreviewController(client: client, sessionID: sessionID, servers: [server], open: server, initialPath: local.path), animated: true)
            return
        }
        guard let page = SignInPage(url) else {
            UIApplication.shared.open(url)
            return
        }
        Task {
            let handsBack = page.comesBack != nil ? await model.features(for: sessionID).contains("login") : false
            SignIn.open(page, sessionID: sessionID, client: client, handsBack: handsBack, over: window)
        }
    }
}

private extension UIViewController {
    var top: UIViewController {
        var top = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
