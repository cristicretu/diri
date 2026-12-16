import CoreGraphics
import Foundation

// MARK: - Endpoint & URL Parsing

/// A resolved WebSocket target for a `diri-reflex` or `cua_stream` live window stream.
struct LiveStreamEndpoint: Equatable, Hashable, Sendable, Codable, Identifiable {
    var wsURL: URL
    var token: String?
    var title: String?

    var id: String { wsURL.absoluteString }

    var hostDisplay: String {
        guard let host = wsURL.host else { return wsURL.absoluteString }
        if let port = wsURL.port { return "\(host):\(port)" }
        return host
    }

    /// Parses any user-pasted or discovered stream URL into a normalized WebSocket endpoint:
    /// - `http://192.168.1.5:8765/?token=abc` -> `ws://192.168.1.5:8765/ws?token=abc`
    /// - `https://mac.tail.ts.net:8765/?token=abc` -> `wss://mac.tail.ts.net:8765/ws?token=abc`
    /// - `ws://100.64.0.2:8765/ws?token=abc` -> preserved
    /// - `diri://stream?url=http%3A%2F%2F...&token=...&title=...`
    /// - `diri://stream?host=100.64.0.2&port=8765&token=abc`
    static func parse(_ raw: String, fallbackToken: String? = nil, title: String? = nil) -> LiveStreamEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else { return nil }
        let scheme = components.scheme?.lowercased() ?? ""

        if scheme == "diri" {
            return parseDeepLink(components, fallbackToken: fallbackToken, fallbackTitle: title)
        }

        switch scheme {
        case "http":
            components.scheme = "ws"
        case "https":
            components.scheme = "wss"
        case "ws", "wss":
            break
        default:
            return nil
        }

        guard let host = components.host, !host.isEmpty else { return nil }

        // Normalize path: bare root `/` or empty path maps to `/ws`.
        let path = components.path
        if path.isEmpty || path == "/" || path == "/index.html" {
            components.path = "/ws"
        }

        var queryItems = components.queryItems ?? []
        let existingToken = queryItems.first { $0.name == "token" }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedToken = (existingToken?.isEmpty == false ? existingToken : nil)
            ?? (fallbackToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? fallbackToken?.trimmingCharacters(in: .whitespacesAndNewlines) : nil)

        if let resolvedToken, existingToken == nil {
            queryItems.append(URLQueryItem(name: "token", value: resolvedToken))
            components.queryItems = queryItems
        }

        components.fragment = nil
        guard let url = components.url else { return nil }
        return LiveStreamEndpoint(wsURL: url, token: resolvedToken, title: title)
    }

    private static func parseDeepLink(_ components: URLComponents, fallbackToken: String?, fallbackTitle: String?) -> LiveStreamEndpoint? {
        let route = (components.host ?? "").lowercased()
        let path = components.path.lowercased()
        guard route == "stream" || path == "/stream" || path == "stream" else { return nil }

        let items = components.queryItems ?? []
        func item(_ name: String) -> String? {
            let value = items.first { $0.name == name }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }

        let explicitToken = item("token") ?? fallbackToken
        let explicitTitle = item("title") ?? fallbackTitle

        if let target = item("ws") ?? item("url") {
            return parse(target, fallbackToken: explicitToken, title: explicitTitle)
        }

        if let host = item("host") {
            let scheme = (item("tls") == "1" || item("tls") == "true") ? "wss" : "ws"
            var target = URLComponents()
            target.scheme = scheme
            target.host = host
            if let portText = item("port"), let port = Int(portText), port > 0, port <= 65535 {
                target.port = port
            }
            target.path = "/ws"
            if let explicitToken {
                target.queryItems = [URLQueryItem(name: "token", value: explicitToken)]
            }
            guard let wsURL = target.url else { return nil }
            return LiveStreamEndpoint(wsURL: wsURL, token: explicitToken, title: explicitTitle)
        }

        return nil
    }

    /// Builds the WebSocket upgrade `URLRequest`, attaching `Authorization: Bearer <token>`
    /// alongside the `?token=` query parameter for compatibility with both auth paths.
    func makeWebSocketRequest() -> URLRequest {
        var request = URLRequest(url: wsURL)
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

// MARK: - Binary Wire Protocol

/// Parsed ISO/IEC 14496-15 `avcC` decoder configuration record.
struct AVCCConfig: Equatable, Sendable {
    var profileIndication: UInt8
    var profileCompatibility: UInt8
    var levelIndication: UInt8
    var nalLengthSize: Int
    var sps: [Data]
    var pps: [Data]
    var raw: Data

    /// Extracts SPS and PPS NAL units from a raw ISO/IEC 14496-15 `avcC` record.
    static func parse(_ data: Data) -> AVCCConfig? {
        guard data.count >= 7 else { return nil }
        return data.withUnsafeBytes { rawBuffer -> AVCCConfig? in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            guard bytes[0] == 0x01 else { return nil } // configurationVersion == 1
            let profile = bytes[1]
            let compat = bytes[2]
            let level = bytes[3]
            let nalLengthSize = Int(bytes[4] & 0x03) + 1
            guard (1 ... 4).contains(nalLengthSize) else { return nil }

            let spsCount = Int(bytes[5] & 0x1F)
            var cursor = 6
            var spsList: [Data] = []
            spsList.reserveCapacity(spsCount)

            for _ in 0 ..< spsCount {
                guard cursor + 2 <= bytes.count else { return nil }
                let length = (Int(bytes[cursor]) << 8) | Int(bytes[cursor + 1])
                cursor += 2
                guard length > 0, cursor + length <= bytes.count else { return nil }
                spsList.append(Data(bytes[cursor ..< cursor + length]))
                cursor += length
            }

            guard cursor < bytes.count else { return nil }
            let ppsCount = Int(bytes[cursor])
            cursor += 1
            var ppsList: [Data] = []
            ppsList.reserveCapacity(ppsCount)

            for _ in 0 ..< ppsCount {
                guard cursor + 2 <= bytes.count else { return nil }
                let length = (Int(bytes[cursor]) << 8) | Int(bytes[cursor + 1])
                cursor += 2
                guard length > 0, cursor + length <= bytes.count else { return nil }
                ppsList.append(Data(bytes[cursor ..< cursor + length]))
                cursor += length
            }

            guard !spsList.isEmpty, !ppsList.isEmpty else { return nil }
            return AVCCConfig(
                profileIndication: profile,
                profileCompatibility: compat,
                levelIndication: level,
                nalLengthSize: nalLengthSize,
                sps: spsList,
                pps: ppsList,
                raw: data
            )
        }
    }
}

/// Decoded server -> client binary WebSocket frame.
///
/// Matches both `diri-reflex/src/stream_server.mm` and `diri-odin/cua/src/stream.odin`:
/// - `0x02`: `[0x02][u16be width][u16be height][raw avcC]` (also accepts bare `[0x02][raw avcC]`)
/// - `0x01`: `[0x01][u8 flags (bit0=keyframe)][u32be width][u32be height][u64be pts_us][AVCC NALUs]`
/// - `0x04`: `[0x04][u32be width][u32be height][JPEG]` (`diri-reflex`) or `[0x04][JPEG]` (`cua_stream` CDP)
enum LiveStreamFrame: Equatable, Sendable {
    case h264Config(width: Int, height: Int, config: AVCCConfig)
    case h264Frame(isKeyframe: Bool, width: Int, height: Int, ptsMicros: UInt64, payload: Data)
    case jpegFrame(width: Int?, height: Int?, payload: Data)

    static let tagH264Frame: UInt8 = 0x01
    static let tagH264Config: UInt8 = 0x02
    static let tagJPEGFrame: UInt8 = 0x04

    static func parse(_ data: Data) -> LiveStreamFrame? {
        guard let tag = data.first else { return nil }
        switch tag {
        case tagH264Config:
            return parseH264Config(data)
        case tagH264Frame:
            return parseH264Frame(data)
        case tagJPEGFrame:
            return parseJPEGFrame(data)
        default:
            return nil
        }
    }

    private static func parseH264Config(_ data: Data) -> LiveStreamFrame? {
        // Primary `diri-reflex` layout: [0x02][u16be width][u16be height][avcC...]
        if data.count >= 5 + 7 {
            let width = Int(readBE16(data, at: 1))
            let height = Int(readBE16(data, at: 3))
            let avccData = Data(data.dropFirst(5))
            if let config = AVCCConfig.parse(avccData) {
                return .h264Config(width: width, height: height, config: config)
            }
        }
        // Fallback bare layout: [0x02][avcC...]
        if data.count >= 1 + 7 {
            let avccData = Data(data.dropFirst(1))
            if let config = AVCCConfig.parse(avccData) {
                return .h264Config(width: 0, height: 0, config: config)
            }
        }
        return nil
    }

    private static func parseH264Frame(_ data: Data) -> LiveStreamFrame? {
        // `diri-reflex` layout:
        // [0x01][u8 flags][u32be width][u32be height][u64be pts_us][AVCC NALU payload...]
        guard data.count > 18 else { return nil }
        let flags = data[data.index(data.startIndex, offsetBy: 1)]
        let isKeyframe = (flags & 0x01) != 0
        let width = Int(readBE32(data, at: 2))
        let height = Int(readBE32(data, at: 6))
        let ptsMicros = readBE64(data, at: 10)
        let payload = Data(data.dropFirst(18))
        guard !payload.isEmpty else { return nil }
        return .h264Frame(
            isKeyframe: isKeyframe,
            width: width,
            height: height,
            ptsMicros: ptsMicros,
            payload: payload
        )
    }

    private static func parseJPEGFrame(_ data: Data) -> LiveStreamFrame? {
        guard data.count > 3 else { return nil }
        let b1 = data[data.index(data.startIndex, offsetBy: 1)]
        let b2 = data[data.index(data.startIndex, offsetBy: 2)]
        // Tier 2 headless CDP (`stream.odin`): [0x04][0xFF 0xD8 ...]
        if b1 == 0xFF && b2 == 0xD8 {
            return .jpegFrame(width: nil, height: nil, payload: Data(data.dropFirst(1)))
        }
        // `diri-reflex` JPEG fallback (`stream_server.mm`): [0x04][u32be w][u32be h][0xFF 0xD8 ...]
        guard data.count > 9 else { return nil }
        let width = Int(readBE32(data, at: 1))
        let height = Int(readBE32(data, at: 5))
        let payload = Data(data.dropFirst(9))
        guard !payload.isEmpty else { return nil }
        return .jpegFrame(width: width > 0 ? width : nil, height: height > 0 ? height : nil, payload: payload)
    }

    private static func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.index(data.startIndex, offsetBy: offset)
        let b0 = UInt16(data[base])
        let b1 = UInt16(data[data.index(after: base)])
        return (b0 << 8) | b1
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.index(data.startIndex, offsetBy: offset)
        var value: UInt32 = 0
        for i in 0 ..< 4 {
            value = (value << 8) | UInt32(data[data.index(base, offsetBy: i)])
        }
        return value
    }

    private static func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        let base = data.index(data.startIndex, offsetBy: offset)
        var value: UInt64 = 0
        for i in 0 ..< 8 {
            value = (value << 8) | UInt64(data[data.index(base, offsetBy: i)])
        }
        return value
    }
}

// MARK: - Telemetry JSON (Server -> Client)

struct LiveStreamStats: Decodable, Equatable, Sendable {
    var type: String
    var wid: UInt32?
    var title: String?
    var app: String?
    var backend: String?
    var codec: String?
    var width: Int?
    var height: Int?
    var fps: Double?
    var encodeP50Ms: Double?
    var kbps: Double?
    var framesSent: UInt64?
    var idle: Bool?
    var interactive: Bool?

    private enum CodingKeys: String, CodingKey {
        case type, wid, title, app, backend, codec, width, height, fps
        case encodeP50Ms = "encode_p50_ms"
        case kbps
        case framesSent = "frames_sent"
        case idle, interactive
    }

    var isCDPBackend: Bool {
        backend == "cdp_mjpeg"
    }

    var displayTitle: String {
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanApp = app?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanTitle.isEmpty && !cleanApp.isEmpty && !cleanTitle.localizedStandardContains(cleanApp) {
            return "\(cleanApp) — \(cleanTitle)"
        }
        if !cleanTitle.isEmpty { return cleanTitle }
        if !cleanApp.isEmpty { return cleanApp }
        return isCDPBackend ? "Browser Tab" : "Mac Window"
    }
}

// MARK: - Input JSON Events (Client -> Server)

enum LiveStreamProtocolDialect: Equatable, Sendable {
    /// `diri-reflex` hardware VideoToolbox server (`nx`, `ny`, `count`, `drag`).
    case reflex
    /// `diri-odin` Tier 2 headless CDP server (`x`, `y`, `double`).
    case cdp
}

enum LiveStreamMouseButton: String, Equatable, Sendable {
    case left
    case right
}

enum LiveStreamSpecialKey: String, CaseIterable, Equatable, Sendable {
    case returnKey = "Return"
    case escape = "Escape"
    case backspace = "Backspace"
    case tab = "Tab"

    var label: String {
        switch self {
        case .returnKey: "Return"
        case .escape: "Esc"
        case .backspace: "Delete"
        case .tab: "Tab"
        }
    }

    var wireKeyForCDP: String {
        switch self {
        case .returnKey: "Enter"
        default: rawValue
        }
    }
}

enum LiveStreamInputEvent: Equatable, Sendable {
    case click(nx: Double, ny: Double, button: LiveStreamMouseButton, count: Int)
    case drag(nx1: Double, ny1: Double, nx2: Double, ny2: Double)
    case scroll(nx: Double, ny: Double, dx: Int, dy: Int)
    case type(text: String)
    case key(LiveStreamSpecialKey)
    case keyframe

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(max(value, 0.0), 1.0)
    }

    /// Encodes the event to a JSON UTF-8 string matching the target server dialect.
    func encodeJSON(dialect: LiveStreamProtocolDialect = .reflex) -> String? {
        let dict: [String: Any]
        switch self {
        case let .click(nx, ny, button, count):
            let cx = Self.clampUnit(nx)
            let cy = Self.clampUnit(ny)
            let clampedCount = min(max(count, 1), 3)
            switch dialect {
            case .reflex:
                dict = [
                    "type": "click",
                    "nx": cx,
                    "ny": cy,
                    "button": button.rawValue,
                    "count": clampedCount,
                ]
            case .cdp:
                dict = [
                    "type": "click",
                    "x": cx,
                    "y": cy,
                    "button": button.rawValue,
                    "double": clampedCount >= 2,
                ]
            }

        case let .drag(nx1, ny1, nx2, ny2):
            dict = [
                "type": "drag",
                "nx1": Self.clampUnit(nx1),
                "ny1": Self.clampUnit(ny1),
                "nx2": Self.clampUnit(nx2),
                "ny2": Self.clampUnit(ny2),
            ]

        case let .scroll(nx, ny, dx, dy):
            let cx = Self.clampUnit(nx)
            let cy = Self.clampUnit(ny)
            switch dialect {
            case .reflex:
                dict = ["type": "scroll", "nx": cx, "ny": cy, "dx": dx, "dy": dy]
            case .cdp:
                dict = ["type": "scroll", "x": cx, "y": cy, "dx": dx * 12, "dy": dy * 12]
            }

        case let .type(text):
            dict = ["type": "type", "text": text]

        case let .key(specialKey):
            let wireKey = dialect == .cdp ? specialKey.wireKeyForCDP : specialKey.rawValue
            dict = ["type": "key", "key": wireKey]

        case .keyframe:
            dict = ["type": "keyframe"]
        }

        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Aspect-Fit & Zoom Coordinate Mapping

/// Pure geometry mapper between iOS touch points on a letterboxed/pillarboxed,
/// optionally pinch-zoomed video surface and normalized Mac window coordinates `(nx, ny) ∈ [0, 1]`.
struct LiveStreamViewportMapper: Equatable, Sendable {
    var containerSize: CGSize
    var videoSize: CGSize
    var zoomScale: CGFloat = 1.0
    var panOffset: CGSize = .zero

    /// Aspect-fit rectangle of the unzoomed video inside `containerSize`.
    var baseFittedRect: CGRect {
        guard containerSize.width > 0, containerSize.height > 0,
              videoSize.width > 0, videoSize.height > 0
        else { return .zero }

        let containerAspect = containerSize.width / containerSize.height
        let videoAspect = videoSize.width / videoSize.height

        let drawWidth: CGFloat
        let drawHeight: CGFloat
        if videoAspect > containerAspect {
            // Letterboxed (black bars top & bottom)
            drawWidth = containerSize.width
            drawHeight = containerSize.width / videoAspect
        } else {
            // Pillarboxed (black bars left & right)
            drawHeight = containerSize.height
            drawWidth = containerSize.height * videoAspect
        }

        return CGRect(
            x: (containerSize.width - drawWidth) * 0.5,
            y: (containerSize.height - drawHeight) * 0.5,
            width: drawWidth,
            height: drawHeight
        )
    }

    /// Rectangle of the rendered video after applying center-anchored `zoomScale` and `panOffset`.
    var displayedVideoRect: CGRect {
        let base = baseFittedRect
        guard base.width > 0, base.height > 0 else { return .zero }
        let scale = max(1.0, zoomScale)
        let centerX = containerSize.width * 0.5
        let centerY = containerSize.height * 0.5

        let scaledW = base.width * scale
        let scaledH = base.height * scale
        let originX = centerX + (base.minX - centerX) * scale + panOffset.width
        let originY = centerY + (base.minY - centerY) * scale + panOffset.height
        return CGRect(x: originX, y: originY, width: scaledW, height: scaledH)
    }

    /// Clamps a candidate pan offset so the zoomed video stays within view bounds.
    func clampedPan(_ proposed: CGSize) -> CGSize {
        let scale = max(1.0, zoomScale)
        guard scale > 1.001 else { return .zero }
        let base = baseFittedRect
        let maxX = max(0, (base.width * scale - containerSize.width) * 0.5)
        let maxY = max(0, (base.height * scale - containerSize.height) * 0.5)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }

    /// Maps a point in container space to normalized `(nx, ny) ∈ [0, 1]`.
    /// When `clampingOutside` is false, taps in the black letterbox/pillarbox margin return `nil`.
    func normalizedPoint(for point: CGPoint, clampingOutside: Bool = false) -> (nx: Double, ny: Double)? {
        let rect = displayedVideoRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        let rawX = (point.x - rect.minX) / rect.width
        let rawY = (point.y - rect.minY) / rect.height
        if !clampingOutside && (rawX < 0 || rawX > 1 || rawY < 0 || rawY > 1) {
            return nil
        }
        return (
            nx: Double(min(max(rawX, 0), 1)),
            ny: Double(min(max(rawY, 0), 1))
        )
    }

    /// Inverse mapping from normalized `(nx, ny)` back to container coordinates.
    func containerPoint(forNormalized nx: Double, ny: Double) -> CGPoint {
        let rect = displayedVideoRect
        return CGPoint(
            x: rect.minX + rect.width * CGFloat(nx),
            y: rect.minY + rect.height * CGFloat(ny)
        )
    }
}

// MARK: - Discovered Mac Streams (via `/api/cua/streams`)

struct DiscoveredLiveStream: Decodable, Equatable, Identifiable, Sendable {
    var streamID: String
    var wid: UInt32?
    var title: String
    var app: String
    var port: Int
    var url: String
    var lanURL: String
    var tailscaleURL: String
    var proxyWSPath: String? = nil
    var width: Int
    var height: Int
    var viewers: Int?
    var fps: Double?
    var encodeP50Ms: Double?
    var kbps: Double?
    var idle: Bool?
    var interactive: Bool?

    var id: String { streamID.isEmpty ? "\(wid ?? 0)-\(port)" : streamID }

    private enum CodingKeys: String, CodingKey {
        case streamID = "stream_id"
        case wid, title, app, port, url
        case lanURL = "lan_url"
        case tailscaleURL = "tailscale_url"
        case proxyWSPath = "proxy_ws_path"
        case width, height, viewers, fps
        case encodeP50Ms = "encode_p50_ms"
        case kbps, idle, interactive
    }

    var displayTitle: String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanApp = app.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty && !cleanApp.isEmpty && !cleanTitle.localizedStandardContains(cleanApp) {
            return "\(cleanApp) — \(cleanTitle)"
        }
        if !cleanTitle.isEmpty { return cleanTitle }
        if !cleanApp.isEmpty { return cleanApp }
        return "Window #\(wid ?? 0)"
    }

    /// Returns an ordered, deduplicated list of WebSocket endpoints to attempt with automatic failover:
    /// 1. Signed Mac gateway WebSocket proxy (`ws(s)://<gatewayHost>:<gatewayPort><proxy_ws_path>` using `gatewayToken`)
    /// 2. Direct `tailscale_url` (using the stream's own token)
    /// 3. Direct `lan_url` (using the stream's own token)
    /// 4. Fallback `url` (if non-loopback, or if no direct candidate was produced)
    func candidateEndpoints(gatewayBaseURL: URL?, gatewayToken: String?) -> [LiveStreamEndpoint] {
        var result: [LiveStreamEndpoint] = []
        var seen = Set<String>()

        func appendUnique(_ endpoint: LiveStreamEndpoint?) {
            guard let endpoint else { return }
            let key = endpoint.wsURL.absoluteString
            if seen.insert(key).inserted {
                result.append(endpoint)
            }
        }

        // 1. Signed Gateway WS Proxy (preferred: tunnels over `:7380`, no random ports or LAN blocks)
        if let gatewayBaseURL,
           let rawProxyPath = proxyWSPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawProxyPath.isEmpty,
           var comps = URLComponents(url: gatewayBaseURL, resolvingAgainstBaseURL: false),
           let host = comps.host, !host.isEmpty
        {
            switch comps.scheme?.lowercased() {
            case "http", "ws":
                comps.scheme = "ws"
            case "https", "wss":
                comps.scheme = "wss"
            default:
                comps.scheme = nil
            }
            if comps.scheme != nil {
                comps.path = rawProxyPath.hasPrefix("/") ? rawProxyPath : "/\(rawProxyPath)"
                let cleanToken = gatewayToken?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedToken = (cleanToken?.isEmpty == false) ? cleanToken : nil
                if let resolvedToken {
                    comps.queryItems = [URLQueryItem(name: "token", value: resolvedToken)]
                } else {
                    comps.queryItems = nil
                }
                comps.fragment = nil
                if let wsURL = comps.url {
                    appendUnique(LiveStreamEndpoint(wsURL: wsURL, token: resolvedToken, title: displayTitle))
                }
            }
        }

        // 2. Direct Tailscale stream URL (with stream token)
        if !tailscaleURL.isEmpty,
           let parsed = LiveStreamEndpoint.parse(tailscaleURL, title: displayTitle),
           !Self.isLoopbackHost(parsed.wsURL.host)
        {
            appendUnique(parsed)
        }

        // 3. Direct LAN stream URL (with stream token)
        if !lanURL.isEmpty,
           let parsed = LiveStreamEndpoint.parse(lanURL, title: displayTitle),
           !Self.isLoopbackHost(parsed.wsURL.host)
        {
            appendUnique(parsed)
        }

        // 4. Fallback `url` if direct (non-loopback)
        if !url.isEmpty,
           let parsed = LiveStreamEndpoint.parse(url, title: displayTitle)
        {
            if !Self.isLoopbackHost(parsed.wsURL.host) {
                appendUnique(parsed)
            } else if result.isEmpty {
                // Last resort: rewrite loopback stream URL onto the paired gateway's host, else keep as-is.
                if let gatewayHost = gatewayBaseURL?.host, !gatewayHost.isEmpty,
                   var comps = URLComponents(url: parsed.wsURL, resolvingAgainstBaseURL: false)
                {
                    comps.host = gatewayHost
                    if let rewritten = comps.url {
                        appendUnique(LiveStreamEndpoint(wsURL: rewritten, token: parsed.token, title: displayTitle))
                    }
                }
                if result.isEmpty {
                    appendUnique(parsed)
                }
            }
        }

        return result
    }

    private static func isLoopbackHost(_ host: String?) -> Bool {
        guard let h = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return h == "127.0.0.1" || h == "localhost" || h == "::1" || h == "[::1]"
    }

    /// Selects the best reachable WebSocket endpoint given the paired gateway's host.
    /// Prefers Tailscale when paired over Tailscale (100.64.0.0/10 or `.ts.net`),
    /// otherwise prefers LAN, with fallback to rewriting the gateway's host onto the stream port.
    func preferredEndpoint(gatewayHost: String?) -> LiveStreamEndpoint? {
        let isTailscaleGateway = Self.isTailscaleHost(gatewayHost)
        let candidates: [String] = isTailscaleGateway
            ? [tailscaleURL, lanURL, url]
            : [lanURL, tailscaleURL, url]

        for candidate in candidates where !candidate.isEmpty {
            if let parsed = LiveStreamEndpoint.parse(candidate, title: displayTitle),
               !Self.isLoopbackHost(parsed.wsURL.host)
            {
                return parsed
            }
        }

        // Last resort: rewrite loopback stream URL onto the paired gateway's host.
        if let gatewayHost, !gatewayHost.isEmpty,
           let parsed = LiveStreamEndpoint.parse(url, title: displayTitle),
           var comps = URLComponents(url: parsed.wsURL, resolvingAgainstBaseURL: false)
        {
            comps.host = gatewayHost
            if let rewritten = comps.url {
                return LiveStreamEndpoint(wsURL: rewritten, token: parsed.token, title: displayTitle)
            }
        }

        return LiveStreamEndpoint.parse(url, title: displayTitle)
    }

    static func isTailscaleHost(_ host: String?) -> Bool {
        guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !host.isEmpty else {
            return false
        }
        if host.hasSuffix(".ts.net") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (parts[1] & 0xC0) == 64
    }
}
