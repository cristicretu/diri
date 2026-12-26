import UIKit
import WebKit

/// A web server a session started on the Mac, open on the phone: back,
/// the address, reload and close. Pull down to reload too.
@MainActor
final class PreviewController: UIViewController, WKNavigationDelegate {
    private let relay: PreviewRelay
    private let servers: [PreviewServer]
    private let gatewayHost: String?
    private let initialPath: String?
    private var server: PreviewServer
    /// Mac port to the address loaded for it here.
    private var addresses: [Int: String] = [:]
    private let web: WKWebView
    private let bar = UIView()
    private let line = UIView()
    private let progress = UIView()
    private let back = OdinButton(.chevronRight, 17, label: "Back")
    private let address = UIButton(type: .system)
    private let reload = OdinButton(.refresh, 16, label: "Reload")
    private let close = OdinButton(.close, 17, label: "Close")
    private let notice = UILabel(Odin.font(15), Odin.Ink.secondary, lines: 0)
    private var watching: [NSKeyValueObservation] = []

    init(client: DiriClient, sessionID: String, servers: [PreviewServer], open server: PreviewServer, initialPath: String? = nil) {
        relay = PreviewRelay(client: client, sessionID: sessionID)
        self.servers = servers
        self.server = server
        self.initialPath = initialPath
        gatewayHost = client.endpoint.baseURL.host
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.allowsInlineMediaPlayback = true
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface1
        bar.backgroundColor = Odin.Ink.surface1
        line.backgroundColor = Odin.Ink.border
        progress.backgroundColor = Odin.Ink.link
        progress.alpha = 0

        back.setImage(OdinIcon.chevronRight.image(17).withHorizontallyFlippedOrientation(), for: .normal)
        back.onTap = { [weak self] in self?.web.goBack() }
        back.isEnabled = false
        reload.onTap = { [weak self] in self?.refresh() }
        close.onTap = { [weak self] in self?.dismiss(animated: true) }
        back.accessibilityIdentifier = "preview-back"
        reload.accessibilityIdentifier = "preview-reload"
        close.accessibilityIdentifier = "preview-close"

        address.titleLabel?.font = Odin.font(14)
        address.titleLabel?.lineBreakMode = .byTruncatingMiddle
        address.setTitleColor(Odin.Ink.text, for: .normal)
        address.tintColor = Odin.Ink.text
        address.accessibilityIdentifier = "preview-address"
        address.showsMenuAsPrimaryAction = true
        address.menu = addressMenu()

        notice.textAlignment = .center
        notice.isHidden = true
        notice.backgroundColor = Odin.Ink.surface1
        notice.accessibilityIdentifier = "preview-notice"

        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.isOpaque = false
        web.backgroundColor = Odin.Ink.surface1
        web.accessibilityIdentifier = "preview-page"
        let pull = UIRefreshControl()
        pull.addAction(UIAction { [weak self, weak pull] _ in
            self?.refresh()
            pull?.endRefreshing()
        }, for: .valueChanged)
        web.scrollView.refreshControl = pull
        web.scrollView.addSubview(notice)

        for part in [web, bar, line, progress] as [UIView] { view.addSubview(part) }
        for part in [back, address, reload, close] as [UIView] { bar.addSubview(part) }

        watching = [
            web.observe(\.canGoBack) { [weak self] web, _ in MainActor.assumeIsolated { self?.back.isEnabled = web.canGoBack } },
            web.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.showAddress() } },
            web.observe(\.estimatedProgress) { [weak self] web, _ in MainActor.assumeIsolated { self?.show(progress: web.estimatedProgress, loading: web.isLoading) } },
            web.observe(\.isLoading) { [weak self] web, _ in MainActor.assumeIsolated { self?.show(progress: web.estimatedProgress, loading: web.isLoading) } },
        ]
        relay.onTrouble = { [weak self] trouble in self?.trouble(trouble) }
        showAddress()
        Task { await begin() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { relay.stop() }
    }

    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? { [EscapeKey.command(#selector(closeKey))] }
    @objc private func closeKey() { dismiss(animated: true) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets, top = safe.top, height: CGFloat = 50, side: CGFloat = 44
        bar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: top + height)
        let middle = top + height / 2
        back.frame = CGRect(x: safe.left + 6, y: middle - side / 2, width: side, height: side)
        close.frame = CGRect(x: bar.bounds.width - safe.right - 6 - side, y: middle - side / 2, width: side, height: side)
        reload.frame = close.frame.offsetBy(dx: -side, dy: 0)
        let inset = max(back.frame.maxX, bar.bounds.width - reload.frame.minX) + 4
        address.frame = CGRect(x: inset, y: middle - side / 2, width: bar.bounds.width - inset * 2, height: side)
        line.frame = CGRect(x: 0, y: bar.frame.maxY, width: view.bounds.width, height: 1 / max(traitCollection.displayScale, 1))
        progress.frame.origin.y = bar.frame.maxY - 1
        progress.frame.size.height = 2
        web.frame = CGRect(x: 0, y: line.frame.maxY, width: view.bounds.width, height: view.bounds.height - line.frame.maxY)
        notice.frame = CGRect(x: 0, y: 0, width: web.bounds.width, height: web.scrollView.bounds.height * 0.7)
        layoutProgress()
    }

    // MARK: - Loading

    private func begin() async {
        addresses = await relay.start(servers.map(\.port))
        for host in ["localhost", "127.0.0.1"] {
            let cookie = HTTPCookie(properties: [.name: PreviewRelay.cookieName, .value: relay.secret, .domain: host, .path: "/"])
            if let cookie { await web.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) }
        }
        open(server, path: initialPath)
    }

    private func open(_ next: PreviewServer, path: String? = nil) {
        server = next
        address.menu = addressMenu()
        let suffix = path.map { $0.hasPrefix("/") ? $0 : "/\($0)" } ?? "/"
        guard let where_ = addresses[next.port], let url = URL(string: "http://\(where_)\(suffix)") else {
            say("This preview couldn't start on your \(Device.name).")
            return
        }
        hideNotice()
        web.load(URLRequest(url: url))
    }

    private func refresh() {
        hideNotice()
        if web.url == nil { open(server) } else { web.reload() }
    }

    private func trouble(_ trouble: PreviewRelay.Trouble) {
        switch trouble {
        case let .stopped(port) where port == server.port: say("The server on port \(port) stopped.")
        case .stopped: break
        case .unreachable: say("Your Mac isn't answering.")
        }
    }

    private func say(_ sentence: String) {
        notice.text = sentence
        notice.isHidden = false
        notice.accessibilityLabel = sentence
        shownProgress = 0
        progress.alpha = 0
    }

    private func hideNotice() { notice.isHidden = true }

    /// A new load starts clean; the relay says if the Mac refused it.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { hideNotice() }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        if notice.isHidden { say("This page didn't load.") }
    }

    // MARK: - Address

    /// Port and path: where on the Mac this is.
    private func showAddress() {
        let text: String
        if let url = web.url, let port = url.port {
            var path = url.path.isEmpty ? "/" : url.path
            if let query = url.query, !query.isEmpty { path += "?" + query }
            text = "localhost:\(macPort(for: port))\(path)"
        } else {
            text = "localhost:\(server.port)"
        }
        address.setTitle(text, for: .normal)
        address.accessibilityValue = text
    }

    /// The Mac port behind a port on this iPhone.
    private func macPort(for local: Int) -> Int {
        addresses.first { $0.value.hasSuffix(":\(local)") }?.key ?? local
    }

    private func addressMenu() -> UIMenu {
        var parts: [UIMenuElement] = []
        if servers.count > 1 {
            parts.append(UIMenu(options: .displayInline, children: servers.map { item in
                UIAction(title: item.label, state: item.port == server.port ? .on : .off) { [weak self] _ in self?.open(item) }
            }))
        }
        if server.everywhere == true, let host = gatewayHost, !host.isEmpty {
            parts.append(UIAction(title: "Open in Safari") { [weak self] _ in
                guard let self else { return }
                var components = URLComponents()
                components.scheme = "http"
                components.host = host
                components.port = server.port
                if let url = web.url {
                    components.path = url.path
                    components.query = url.query
                }
                if let url = components.url { UIApplication.shared.open(url) }
            })
        }
        address.isUserInteractionEnabled = !parts.isEmpty
        return UIMenu(children: parts)
    }

    // MARK: - Progress

    private var shownProgress: Double = 0

    private func show(progress value: Double, loading: Bool) {
        shownProgress = loading ? value : 1
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState]) {
            self.layoutProgress()
            self.progress.alpha = loading ? 1 : 0
        }
    }

    private func layoutProgress() {
        progress.frame.size.width = view.bounds.width * shownProgress
    }
}

/// Asks the Mac which web servers a session runs: when it is opened, and
/// again when its status or title changes (a turn ended, `pnpm dev` started).
/// Never on a timer.
@MainActor
final class PreviewFinder {
    var found: (String, [PreviewServer]) -> Void = { _, _ in }
    private var asked: [String: String] = [:]
    private var servers: [String: [PreviewServer]] = [:]

    func known(_ id: String) -> [PreviewServer] { servers[id] ?? [] }

    func look(_ session: SessionRecord, model: AppModel) {
        let key = "\(session.status)|\(session.title)"
        guard asked[session.id] != key else { return }
        asked[session.id] = key
        let id = session.id
        Task {
            guard await model.features(for: id).contains("preview"), let client = model.client(for: id) else { return }
            guard let list = try? await client.previews(id) else {
                asked[id] = nil // ask again next time
                return
            }
            servers[id] = list
            found(id, list)
        }
    }
}
