import CoreGraphics
import Foundation
import Observation

/// Live WebSocket client driving a single hardware-decoded remote Mac window or headless browser tab,
/// with ordered candidate endpoint failover (signed Mac gateway proxy → Tailscale → LAN) and real
/// connection error surfacing.
@MainActor
@Observable
final class LiveStreamClient {
    enum ConnectionState: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        case reconnecting(attempt: Int)
        case failed(String)
    }

    static let defaultConnectTimeout: Duration = .seconds(4)

    private(set) var endpoints: [LiveStreamEndpoint]
    private(set) var activeEndpointIndex: Int = 0
    private(set) var state: ConnectionState = .disconnected
    private(set) var stats: LiveStreamStats?
    private(set) var videoSize: CGSize = .zero
    private(set) var activeCodec: LiveStreamDecoder.ActiveCodec = .none
    private(set) var hasReceivedFrame = false
    private(set) var lastErrorMessage: String?
    private(set) var activeHostLabel: String
    private(set) var triedHosts: [String] = []

    private(set) var decoder: LiveStreamDecoder!
    private var dialect: LiveStreamProtocolDialect = .reflex

    private let session: URLSession
    private let connectTimeout: Duration
    private var socketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var shouldStayConnected = false
    private var reconnectAttempt = 0
    private var connectionToken = 0
    private var hasReceivedStatsOnAttempt = false
    private var hasEstablishedStream = false

    var endpoint: LiveStreamEndpoint {
        endpoints[min(activeEndpointIndex, max(0, endpoints.count - 1))]
    }

    convenience init(
        endpoint: LiveStreamEndpoint,
        configuration: URLSessionConfiguration? = nil,
        connectTimeout: Duration = LiveStreamClient.defaultConnectTimeout
    ) {
        self.init(endpoints: [endpoint], configuration: configuration, connectTimeout: connectTimeout)
    }

    init(
        endpoints: [LiveStreamEndpoint],
        configuration: URLSessionConfiguration? = nil,
        connectTimeout: Duration = LiveStreamClient.defaultConnectTimeout
    ) {
        precondition(!endpoints.isEmpty, "LiveStreamClient requires at least one endpoint")
        self.endpoints = endpoints
        self.activeHostLabel = endpoints[0].hostDisplay
        self.connectTimeout = connectTimeout

        let config = configuration ?? {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 4
            c.timeoutIntervalForResource = 0
            c.waitsForConnectivity = false
            c.requestCachePolicy = .reloadIgnoringLocalCacheData
            return c
        }()
        self.session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        self.decoder = LiveStreamDecoder(callbacks: .init(
            onNeedKeyframe: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.requestKeyframe()
                }
            },
            onFramePresented: { [weak self] size, codec in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if !self.hasReceivedFrame { self.hasReceivedFrame = true }
                    if self.activeCodec != codec { self.activeCodec = codec }
                    if size.width > 0, size.height > 0, self.videoSize != size {
                        self.videoSize = size
                    }
                }
            }
        ))
    }

    var displayTitle: String {
        if let statsTitle = stats?.displayTitle, !statsTitle.isEmpty {
            return statsTitle
        }
        if let title = endpoint.title, !title.isEmpty {
            return title
        }
        return activeHostLabel
    }

    var isInteractive: Bool {
        stats?.interactive ?? true
    }

    var isIdle: Bool {
        stats?.idle ?? false
    }

    // MARK: - Connection Lifecycle

    func connect() {
        connect(endpoints: endpoints)
    }

    func connect(endpoint: LiveStreamEndpoint) {
        connect(endpoints: [endpoint])
    }

    func connect(endpoints newEndpoints: [LiveStreamEndpoint]) {
        guard !newEndpoints.isEmpty else {
            lastErrorMessage = "No reachable stream address."
            state = .failed("No reachable stream address.")
            return
        }
        endpoints = newEndpoints
        activeEndpointIndex = 0
        activeHostLabel = newEndpoints[0].hostDisplay
        shouldStayConnected = true
        reconnectAttempt = 0
        hasEstablishedStream = false
        hasReceivedStatsOnAttempt = false
        lastErrorMessage = nil
        triedHosts = []
        reconnectTask?.cancel()
        reconnectTask = nil
        openSocket()
    }

    func disconnect() {
        shouldStayConnected = false
        reconnectTask?.cancel()
        reconnectTask = nil
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        connectionToken += 1
        socketTask?.cancel(with: .normalClosure, reason: nil)
        socketTask = nil
        decoder.detach()
        state = .disconnected
    }

    /// Re-syncs the hardware H.264 decoder after returning from iOS background.
    func handleForegroundReturn() {
        guard shouldStayConnected else { return }
        decoder.resetForKeyframe(removingDisplayedImage: false)
        if state == .connected {
            requestKeyframe()
        } else {
            reconnectAttempt = 0
            reconnectTask?.cancel()
            openSocket()
        }
    }

    func handleEnterBackground() {
        // Flush stale decode buffers; reconnect cleanly on foreground return.
        decoder.resetForKeyframe(removingDisplayedImage: false)
    }

    private func openSocket() {
        receiveTask?.cancel()
        receiveTask = nil
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        socketTask?.cancel(with: .goingAway, reason: nil)
        socketTask = nil

        connectionToken += 1
        let currentToken = connectionToken
        let currentEndpoint = endpoint
        activeHostLabel = currentEndpoint.hostDisplay
        if !triedHosts.contains(activeHostLabel) {
            triedHosts.append(activeHostLabel)
        }
        hasReceivedStatsOnAttempt = false
        state = (hasEstablishedStream && reconnectAttempt > 0)
            ? .reconnecting(attempt: reconnectAttempt)
            : .connecting
        decoder.resetForKeyframe(removingDisplayedImage: false)

        let task = session.webSocketTask(with: currentEndpoint.makeWebSocketRequest())
        task.maximumMessageSize = 16 * 1024 * 1024 // 16 MiB for high-res keyframes / JPEG
        socketTask = task
        task.resume()

        let timeout = connectTimeout
        connectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, self.connectionToken == currentToken else { return }
            guard !self.hasReceivedStatsOnAttempt else { return }
            self.handleAttemptFailure(
                conciseError: "Connection timed out",
                httpStatus: (self.socketTask?.response as? HTTPURLResponse)?.statusCode
            )
        }

        receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task, token: currentToken)
        }
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask, token: Int) async {
        var requestedInitialKeyframe = false
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard connectionToken == token else { return }
                if !requestedInitialKeyframe {
                    requestedInitialKeyframe = true
                    requestKeyframe()
                }
                switch message {
                case let .data(data):
                    if let frame = LiveStreamFrame.parse(data) {
                        decoder.ingest(frame)
                    }
                case let .string(text):
                    if handleTextMessage(text) {
                        markStreamEstablished()
                    }
                @unknown default:
                    break
                }
            } catch {
                guard connectionToken == token, !Task.isCancelled else { return }
                let status = (task.response as? HTTPURLResponse)?.statusCode
                let message = Self.conciseErrorDescription(for: error, httpStatus: status)
                handleAttemptFailure(conciseError: message, httpStatus: status)
                return
            }
        }
    }

    private func markStreamEstablished() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        hasReceivedStatsOnAttempt = true
        hasEstablishedStream = true
        reconnectAttempt = 0
        lastErrorMessage = nil
        if state != .connected {
            state = .connected
        }
    }

    @discardableResult
    private func handleTextMessage(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(LiveStreamStats.self, from: data),
              decoded.type == "stats"
        else { return false }

        if decoded != stats {
            stats = decoded
        }
        dialect = decoded.isCDPBackend ? .cdp : .reflex
        if let w = decoded.width, let h = decoded.height, w > 0, h > 0 {
            let size = CGSize(width: w, height: h)
            if videoSize != size {
                videoSize = size
            }
        }
        return true
    }

    /// Testable failure & failover transition invoked when an attempt fails or drops.
    func handleAttemptFailure(conciseError: String, httpStatus: Int? = nil) {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        connectionToken += 1
        socketTask?.cancel(with: .abnormalClosure, reason: nil)
        socketTask = nil

        guard shouldStayConnected else {
            state = .disconnected
            return
        }

        lastErrorMessage = conciseError

        // Failure or disconnect before receiving the first `stats` frame:
        // fail over immediately to the next candidate endpoint (proxy -> tailscale -> lan).
        if !hasReceivedStatsOnAttempt {
            if activeEndpointIndex + 1 < endpoints.count {
                activeEndpointIndex += 1
                openSocket()
                return
            }

            // All candidate endpoints exhausted — surface the real error & tried hosts instead of looping blindly.
            shouldStayConnected = false
            state = .failed(conciseError)
            return
        }

        // Mid-stream auth refusal: stop retrying.
        if httpStatus == 401 {
            shouldStayConnected = false
            state = .failed("Unauthorized token. Start a fresh stream from your Mac.")
            return
        }

        // Mid-stream disconnect on an already-established stream: backoff reconnect.
        reconnectAttempt += 1
        state = .reconnecting(attempt: reconnectAttempt)
        let delaySeconds = min(8.0, 0.5 * pow(2.0, Double(min(reconnectAttempt - 1, 4))))
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled else { return }
            self?.openSocket()
        }
    }

    static func conciseErrorDescription(for error: Error, httpStatus: Int?) -> String {
        if let httpStatus {
            switch httpStatus {
            case 401: return "Unauthorized (HTTP 401)"
            case 403: return "Access denied (HTTP 403)"
            case 404: return "Stream not found (HTTP 404)"
            case 502, 503: return "Stream server unavailable (HTTP \(httpStatus))"
            default:
                if httpStatus >= 400 {
                    return "Server error (HTTP \(httpStatus))"
                }
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorTimedOut:
                return "Connection timed out"
            case NSURLErrorCannotConnectToHost:
                return "Connection refused"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "Host not found"
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "Network connection lost"
            case NSURLErrorUserAuthenticationRequired:
                return "Unauthorized (HTTP 401)"
            case NSURLErrorBadServerResponse:
                return "Invalid server response"
            default:
                break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            switch nsError.code {
            case Int(ECONNREFUSED): return "Connection refused"
            case Int(ETIMEDOUT): return "Connection timed out"
            case Int(EHOSTUNREACH), Int(ENETUNREACH): return "Host unreachable"
            case Int(ECONNRESET): return "Connection reset"
            default: break
            }
        }

        let raw = nsError.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "Connection failed" }
        // Never leak query tokens if a system error message includes a URL.
        if let qRange = raw.range(of: "?token=") {
            return String(raw[..<qRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw
    }

    // MARK: - Input Sending

    func sendClick(nx: Double, ny: Double, button: LiveStreamMouseButton = .left, count: Int = 1) {
        guard isInteractive else { return }
        sendEvent(.click(nx: nx, ny: ny, button: button, count: count))
    }

    func sendDrag(nx1: Double, ny1: Double, nx2: Double, ny2: Double) {
        guard isInteractive else { return }
        sendEvent(.drag(nx1: nx1, ny1: ny1, nx2: nx2, ny2: ny2))
    }

    func sendScroll(nx: Double, ny: Double, dx: Int, dy: Int) {
        guard isInteractive, dx != 0 || dy != 0 else { return }
        sendEvent(.scroll(nx: nx, ny: ny, dx: dx, dy: dy))
    }

    func sendText(_ text: String) {
        guard isInteractive, !text.isEmpty else { return }
        sendEvent(.type(text: text))
    }

    func sendKey(_ key: LiveStreamSpecialKey) {
        guard isInteractive else { return }
        sendEvent(.key(key))
    }

    func requestKeyframe() {
        sendEvent(.keyframe)
    }

    private func sendEvent(_ event: LiveStreamInputEvent) {
        guard let task = socketTask, let json = event.encodeJSON(dialect: dialect) else { return }
        task.send(.string(json)) { _ in }
    }
}
