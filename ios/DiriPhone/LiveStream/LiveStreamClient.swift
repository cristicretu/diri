import CoreGraphics
import Foundation
import Observation

/// Live WebSocket client driving a single hardware-decoded remote Mac window or headless browser tab.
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

    let endpoint: LiveStreamEndpoint
    private(set) var state: ConnectionState = .disconnected
    private(set) var stats: LiveStreamStats?
    private(set) var videoSize: CGSize = .zero
    private(set) var activeCodec: LiveStreamDecoder.ActiveCodec = .none
    private(set) var hasReceivedFrame = false

    private(set) var decoder: LiveStreamDecoder!
    private var dialect: LiveStreamProtocolDialect = .reflex

    private let session: URLSession
    private var socketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var shouldStayConnected = false
    private var reconnectAttempt = 0
    private var connectionToken = 0

    init(endpoint: LiveStreamEndpoint, configuration: URLSessionConfiguration? = nil) {
        self.endpoint = endpoint
        let config = configuration ?? {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 10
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
        return endpoint.hostDisplay
    }

    var isInteractive: Bool {
        stats?.interactive ?? true
    }

    var isIdle: Bool {
        stats?.idle ?? false
    }

    // MARK: - Connection Lifecycle

    func connect() {
        shouldStayConnected = true
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        openSocket()
    }

    func disconnect() {
        shouldStayConnected = false
        reconnectTask?.cancel()
        reconnectTask = nil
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
        socketTask?.cancel(with: .goingAway, reason: nil)
        socketTask = nil

        connectionToken += 1
        let currentToken = connectionToken
        state = reconnectAttempt == 0 ? .connecting : .reconnecting(attempt: reconnectAttempt)
        decoder.resetForKeyframe(removingDisplayedImage: false)

        let task = session.webSocketTask(with: endpoint.makeWebSocketRequest())
        task.maximumMessageSize = 16 * 1024 * 1024 // 16 MiB for high-res keyframes / JPEG
        socketTask = task
        task.resume()

        receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task, token: currentToken)
        }
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask, token: Int) async {
        var markedConnected = false
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard connectionToken == token else { return }
                if !markedConnected {
                    markedConnected = true
                    reconnectAttempt = 0
                    state = .connected
                    requestKeyframe()
                }
                switch message {
                case let .data(data):
                    if let frame = LiveStreamFrame.parse(data) {
                        decoder.ingest(frame)
                    }
                case let .string(text):
                    handleTextMessage(text)
                @unknown default:
                    break
                }
            } catch {
                guard connectionToken == token, !Task.isCancelled else { return }
                handleDisconnect(error: error)
                return
            }
        }
    }

    private func handleTextMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(LiveStreamStats.self, from: data),
              decoded.type == "stats"
        else { return }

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
    }

    private func handleDisconnect(error: Error) {
        let httpResponse = socketTask?.response as? HTTPURLResponse
        socketTask?.cancel(with: .abnormalClosure, reason: nil)
        socketTask = nil
        guard shouldStayConnected else {
            state = .disconnected
            return
        }

        // Check for auth refusal (HTTP 401) — stop retrying with an invalid token.
        let nsError = error as NSError
        if httpResponse?.statusCode == 401 || nsError.code == NSURLErrorUserAuthenticationRequired {
            state = .failed("Unauthorized token. Start a fresh stream from your Mac.")
            shouldStayConnected = false
            return
        }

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
