import CoreMedia
import XCTest
@testable import DiriPhone

final class LiveStreamTests: XCTestCase {
    // Genuine Apple VideoToolbox 1280x800 H.264 SPS & PPS parameter sets.
    private static let sampleSPS = Data([
        0x27, 0x64, 0x00, 0x20, 0xAC, 0x56, 0x50, 0x14, 0x01, 0x96, 0x40,
    ])
    private static let samplePPS = Data([
        0x28, 0xEE, 0x3C, 0xB0,
    ])

    private static func makeSampleAVCC(sps: Data = sampleSPS, pps: Data = samplePPS) -> Data {
        var avcc = Data()
        avcc.append(0x01) // configurationVersion
        avcc.append(sps[1]) // profile
        avcc.append(sps[2]) // compat
        avcc.append(sps[3]) // level
        avcc.append(0xFF) // 4-byte NALU length prefix (lengthSizeMinusOne = 3)
        avcc.append(0xE1) // 1 SPS
        avcc.append(UInt8((sps.count >> 8) & 0xFF))
        avcc.append(UInt8(sps.count & 0xFF))
        avcc.append(sps)
        avcc.append(0x01) // 1 PPS
        avcc.append(UInt8((pps.count >> 8) & 0xFF))
        avcc.append(UInt8(pps.count & 0xFF))
        avcc.append(pps)
        return avcc
    }

    private static func appendBE16(_ v: UInt16, to data: inout Data) {
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8(v & 0xFF))
    }

    private static func appendBE32(_ v: UInt32, to data: inout Data) {
        data.append(UInt8((v >> 24) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8(v & 0xFF))
    }

    private static func appendBE64(_ v: UInt64, to data: inout Data) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((v >> UInt64(shift)) & 0xFF))
        }
    }

    // MARK: - Binary Frame Parsing

    func testParseReflexAVCCConfigAndCreateFormatDescription() throws {
        let avcc = Self.makeSampleAVCC()
        var packet = Data([0x02])
        Self.appendBE16(1280, to: &packet)
        Self.appendBE16(800, to: &packet)
        packet.append(avcc)

        let frame = try XCTUnwrap(LiveStreamFrame.parse(packet))
        guard case let .h264Config(width, height, config) = frame else {
            return XCTFail("Expected .h264Config, got \(frame)")
        }
        XCTAssertEqual(width, 1280)
        XCTAssertEqual(height, 800)
        XCTAssertEqual(config.nalLengthSize, 4)
        XCTAssertEqual(config.sps, [Self.sampleSPS])
        XCTAssertEqual(config.pps, [Self.samplePPS])
        XCTAssertEqual(config.raw, avcc)

        let formatDesc = try XCTUnwrap(
            LiveStreamDecoder.makeFormatDescription(from: config),
            "Valid SPS/PPS must build a CMVideoFormatDescription"
        )
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        XCTAssertEqual(dims.width, 1280)
        XCTAssertEqual(dims.height, 800)
    }

    func testParseBareAVCCConfigFallback() throws {
        let avcc = Self.makeSampleAVCC()
        var packet = Data([0x02])
        packet.append(avcc)

        let frame = try XCTUnwrap(LiveStreamFrame.parse(packet))
        guard case let .h264Config(width, height, config) = frame else {
            return XCTFail("Expected .h264Config, got \(frame)")
        }
        XCTAssertEqual(width, 0)
        XCTAssertEqual(height, 0)
        XCTAssertEqual(config.sps, [Self.sampleSPS])
        XCTAssertEqual(config.pps, [Self.samplePPS])
    }

    func testParseH264FrameHeaderAndBuildSampleBuffer() throws {
        // 4-byte length-prefixed AVCC IDR slice payload
        var naluPayload = Data()
        let idrBody = Data([0x65, 0x88, 0x84, 0x21, 0xA0])
        Self.appendBE32(UInt32(idrBody.count), to: &naluPayload)
        naluPayload.append(idrBody)

        let expectedPTS: UInt64 = 1_234_567_890
        var packet = Data([0x01, 0x01]) // tag=0x01, flags=keyframe
        Self.appendBE32(1920, to: &packet)
        Self.appendBE32(1080, to: &packet)
        Self.appendBE64(expectedPTS, to: &packet)
        packet.append(naluPayload)

        let frame = try XCTUnwrap(LiveStreamFrame.parse(packet))
        guard case let .h264Frame(isKeyframe, width, height, ptsMicros, payload) = frame else {
            return XCTFail("Expected .h264Frame, got \(frame)")
        }
        XCTAssertTrue(isKeyframe)
        XCTAssertEqual(width, 1920)
        XCTAssertEqual(height, 1080)
        XCTAssertEqual(ptsMicros, expectedPTS)
        XCTAssertEqual(payload, naluPayload)

        // Verify non-keyframe flag
        packet[1] = 0x00
        let inter = try XCTUnwrap(LiveStreamFrame.parse(packet))
        if case let .h264Frame(isKF, _, _, _, _) = inter {
            XCTAssertFalse(isKF)
        } else {
            XCTFail("Expected inter .h264Frame")
        }

        // Verify CMSampleBuffer construction
        let config = try XCTUnwrap(AVCCConfig.parse(Self.makeSampleAVCC()))
        let desc = try XCTUnwrap(LiveStreamDecoder.makeFormatDescription(from: config))
        let sample = try XCTUnwrap(LiveStreamDecoder.makeSampleBuffer(
            payload: naluPayload,
            formatDescription: desc,
            ptsMicros: expectedPTS,
            isKeyframe: true
        ))
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample).value, Int64(expectedPTS))
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample).timescale, 1_000_000)
    }

    func testParseJPEGFramesForReflexAndCDP() throws {
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9])

        // Reflex JPEG fallback: [0x04][u32be w][u32be h][JPEG...]
        var reflexPkt = Data([0x04])
        Self.appendBE32(1280, to: &reflexPkt)
        Self.appendBE32(720, to: &reflexPkt)
        reflexPkt.append(jpegBytes)

        let reflexFrame = try XCTUnwrap(LiveStreamFrame.parse(reflexPkt))
        XCTAssertEqual(reflexFrame, .jpegFrame(width: 1280, height: 720, payload: jpegBytes))

        // CDP headless tab JPEG: [0x04][JPEG...]
        var cdpPkt = Data([0x04])
        cdpPkt.append(jpegBytes)

        let cdpFrame = try XCTUnwrap(LiveStreamFrame.parse(cdpPkt))
        XCTAssertEqual(cdpFrame, .jpegFrame(width: nil, height: nil, payload: jpegBytes))
    }

    func testMalformedFramesReturnNilSafely() {
        XCTAssertNil(LiveStreamFrame.parse(Data()))
        XCTAssertNil(LiveStreamFrame.parse(Data([0x99, 0x01, 0x02])))
        XCTAssertNil(LiveStreamFrame.parse(Data([0x01, 0x01, 0x00]))) // truncated H.264 header
        XCTAssertNil(LiveStreamFrame.parse(Data([0x02, 0x00, 0x10, 0x00, 0x10, 0x01, 0x42]))) // truncated avcC
        XCTAssertNil(LiveStreamFrame.parse(Data([0x04, 0x00, 0x01]))) // truncated JPEG
    }

    // MARK: - Coordinate Mapping (Letterbox, Pillarbox, Zoom)

    func testLetterboxCoordinateMapping() throws {
        // Portrait iPhone (400x800) displaying 16:9 Mac window (1600x900)
        // Expected fitted rect: width=400, height=225, y=(800-225)/2 = 287.5 .. 512.5
        let mapper = LiveStreamViewportMapper(
            containerSize: CGSize(width: 400, height: 800),
            videoSize: CGSize(width: 1600, height: 900)
        )
        let rect = mapper.baseFittedRect
        XCTAssertEqual(rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(rect.width, 400, accuracy: 0.001)
        XCTAssertEqual(rect.height, 225, accuracy: 0.001)
        XCTAssertEqual(rect.minY, 287.5, accuracy: 0.001)

        // Tap inside top letterbox bar -> nil when not clamping
        XCTAssertNil(mapper.normalizedPoint(for: CGPoint(x: 200, y: 100)))
        let clampedTop = try XCTUnwrap(mapper.normalizedPoint(for: CGPoint(x: 200, y: 100), clampingOutside: true))
        XCTAssertEqual(clampedTop.nx, 0.5, accuracy: 0.001)
        XCTAssertEqual(clampedTop.ny, 0.0, accuracy: 0.001)

        // Exact center
        let center = try XCTUnwrap(mapper.normalizedPoint(for: CGPoint(x: 200, y: 400)))
        XCTAssertEqual(center.nx, 0.5, accuracy: 0.001)
        XCTAssertEqual(center.ny, 0.5, accuracy: 0.001)

        // Top-left & bottom-right video corners
        let tl = try XCTUnwrap(mapper.normalizedPoint(for: CGPoint(x: 0, y: 287.5)))
        XCTAssertEqual(tl.nx, 0.0, accuracy: 0.001)
        XCTAssertEqual(tl.ny, 0.0, accuracy: 0.001)

        let br = try XCTUnwrap(mapper.normalizedPoint(for: CGPoint(x: 400, y: 512.5)))
        XCTAssertEqual(br.nx, 1.0, accuracy: 0.001)
        XCTAssertEqual(br.ny, 1.0, accuracy: 0.001)
    }

    func testPillarboxAndZoomCoordinateMapping() throws {
        // Landscape container (800x400) displaying square 1000x1000 window
        // Expected fitted rect: x=200..600, y=0..400
        var mapper = LiveStreamViewportMapper(
            containerSize: CGSize(width: 800, height: 400),
            videoSize: CGSize(width: 1000, height: 1000)
        )
        XCTAssertNil(mapper.normalizedPoint(for: CGPoint(x: 100, y: 200)))
        XCTAssertNil(mapper.normalizedPoint(for: CGPoint(x: 700, y: 200)))

        let leftEdge = try XCTUnwrap(mapper.normalizedPoint(for: CGPoint(x: 200, y: 200)))
        XCTAssertEqual(leftEdge.nx, 0.0, accuracy: 0.001)
        XCTAssertEqual(leftEdge.ny, 0.5, accuracy: 0.001)

        // Zoom 2x centered -> displayed rect covers x=0..800, y=-200..600
        mapper.zoomScale = 2.0
        let zoomedLeft = try XCTUnwrap(mapper.normalizedPoint(for: CGPoint(x: 0, y: 200)))
        XCTAssertEqual(zoomedLeft.nx, 0.0, accuracy: 0.001)
        XCTAssertEqual(zoomedLeft.ny, 0.5, accuracy: 0.001)

        // Pan right by 50pt -> round-trip inverse mapping
        mapper.panOffset = CGSize(width: 50, height: -40)
        let roundTripPoint = mapper.containerPoint(forNormalized: 0.25, ny: 0.75)
        let back = try XCTUnwrap(mapper.normalizedPoint(for: roundTripPoint))
        XCTAssertEqual(back.nx, 0.25, accuracy: 0.001)
        XCTAssertEqual(back.ny, 0.75, accuracy: 0.001)
    }

    // MARK: - Input JSON Serialization

    func testReflexInputEventJSONSerialization() throws {
        func decodeDict(_ json: String?) throws -> [String: Any] {
            let str = try XCTUnwrap(json)
            let obj = try JSONSerialization.jsonObject(with: Data(str.utf8))
            return try XCTUnwrap(obj as? [String: Any])
        }

        let click = try decodeDict(LiveStreamInputEvent.click(nx: 0.25, ny: 0.75, button: .right, count: 2).encodeJSON(dialect: .reflex))
        XCTAssertEqual(click["type"] as? String, "click")
        XCTAssertEqual(click["nx"] as? Double ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(click["ny"] as? Double ?? -1, 0.75, accuracy: 0.0001)
        XCTAssertEqual(click["button"] as? String, "right")
        XCTAssertEqual(click["count"] as? Int, 2)

        let drag = try decodeDict(LiveStreamInputEvent.drag(nx1: -0.5, ny1: 0.2, nx2: 1.5, ny2: 0.8).encodeJSON(dialect: .reflex))
        XCTAssertEqual(drag["type"] as? String, "drag")
        XCTAssertEqual(drag["nx1"] as? Double ?? -1, 0.0, accuracy: 0.0001) // clamped
        XCTAssertEqual(drag["nx2"] as? Double ?? -1, 1.0, accuracy: 0.0001) // clamped

        let scroll = try decodeDict(LiveStreamInputEvent.scroll(nx: 0.5, ny: 0.5, dx: 0, dy: -3).encodeJSON(dialect: .reflex))
        XCTAssertEqual(scroll["type"] as? String, "scroll")
        XCTAssertEqual(scroll["dy"] as? Int, -3)

        let typed = try decodeDict(LiveStreamInputEvent.type(text: "hello world").encodeJSON(dialect: .reflex))
        XCTAssertEqual(typed["type"] as? String, "type")
        XCTAssertEqual(typed["text"] as? String, "hello world")

        let key = try decodeDict(LiveStreamInputEvent.key(.returnKey).encodeJSON(dialect: .reflex))
        XCTAssertEqual(key["type"] as? String, "key")
        XCTAssertEqual(key["key"] as? String, "Return")

        let kf = try decodeDict(LiveStreamInputEvent.keyframe.encodeJSON(dialect: .reflex))
        XCTAssertEqual(kf["type"] as? String, "keyframe")
    }

    func testCDPInputEventJSONSerialization() throws {
        let clickStr = try XCTUnwrap(LiveStreamInputEvent.click(nx: 0.4, ny: 0.6, button: .left, count: 2).encodeJSON(dialect: .cdp))
        let click = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(clickStr.utf8)) as? [String: Any])
        XCTAssertEqual(click["type"] as? String, "click")
        XCTAssertEqual(click["x"] as? Double ?? -1, 0.4, accuracy: 0.0001)
        XCTAssertEqual(click["y"] as? Double ?? -1, 0.6, accuracy: 0.0001)
        XCTAssertEqual(click["double"] as? Bool, true)

        let keyStr = try XCTUnwrap(LiveStreamInputEvent.key(.returnKey).encodeJSON(dialect: .cdp))
        let key = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(keyStr.utf8)) as? [String: Any])
        XCTAssertEqual(key["key"] as? String, "Enter")
    }

    // MARK: - URL & Deep Link Parsing

    func testStreamURLParsingAndSchemeUpgrade() throws {
        let lan = try XCTUnwrap(LiveStreamEndpoint.parse("http://192.168.1.42:8765/?token=deadbeef"))
        XCTAssertEqual(lan.wsURL.absoluteString, "ws://192.168.1.42:8765/ws?token=deadbeef")
        XCTAssertEqual(lan.token, "deadbeef")
        XCTAssertEqual(lan.makeWebSocketRequest().value(forHTTPHeaderField: "Authorization"), "Bearer deadbeef")

        let tls = try XCTUnwrap(LiveStreamEndpoint.parse("https://mac.tail.ts.net:8765/?token=cafe"))
        XCTAssertEqual(tls.wsURL.absoluteString, "wss://mac.tail.ts.net:8765/ws?token=cafe")
        XCTAssertEqual(tls.token, "cafe")

        let directWS = try XCTUnwrap(LiveStreamEndpoint.parse("ws://100.64.0.9:9900/ws?token=abc123"))
        XCTAssertEqual(directWS.wsURL.absoluteString, "ws://100.64.0.9:9900/ws?token=abc123")

        let deepURL = try XCTUnwrap(LiveStreamEndpoint.parse(
            "diri://stream?url=http%3A%2F%2F100.64.0.9%3A8765%2F%3Ftoken%3Dabc&title=Safari"
        ))
        XCTAssertEqual(deepURL.wsURL.absoluteString, "ws://100.64.0.9:8765/ws?token=abc")
        XCTAssertEqual(deepURL.title, "Safari")

        let deepHost = try XCTUnwrap(LiveStreamEndpoint.parse(
            "diri://stream?host=100.64.0.9&port=8765&token=tok99&title=Xcode"
        ))
        XCTAssertEqual(deepHost.wsURL.absoluteString, "ws://100.64.0.9:8765/ws?token=tok99")
        XCTAssertEqual(deepHost.token, "tok99")
        XCTAssertEqual(deepHost.title, "Xcode")

        XCTAssertNil(LiveStreamEndpoint.parse(""))
        XCTAssertNil(LiveStreamEndpoint.parse("ftp://192.168.1.1/ws"))
        XCTAssertNil(LiveStreamEndpoint.parse("diri://other?foo=bar"))
    }

    // MARK: - Stats Decoding & Endpoint Preference

    func testStatsDecodingBothFormats() throws {
        let reflexJSON = """
        {"type":"stats","wid":4242,"title":"GitHub","app":"Safari","width":1280,"height":800,"fps":29.8,"encode_p50_ms":0.62,"kbps":840.5,"idle":false,"interactive":true}
        """
        let reflex = try JSONDecoder().decode(LiveStreamStats.self, from: Data(reflexJSON.utf8))
        XCTAssertEqual(reflex.wid, 4242)
        XCTAssertEqual(reflex.displayTitle, "Safari — GitHub")
        XCTAssertEqual(reflex.encodeP50Ms ?? 0, 0.62, accuracy: 0.001)
        XCTAssertFalse(reflex.isCDPBackend)

        let cdpJSON = """
        {"type":"stats","backend":"cdp_mjpeg","codec":"jpeg","width":1280,"height":900,"fps":15.0,"frames_sent":12,"idle":true,"interactive":true}
        """
        let cdp = try JSONDecoder().decode(LiveStreamStats.self, from: Data(cdpJSON.utf8))
        XCTAssertTrue(cdp.isCDPBackend)
        XCTAssertEqual(cdp.idle, true)
        XCTAssertEqual(cdp.displayTitle, "Browser Tab")
    }

    func testDiscoveredStreamPrefersMatchingNetwork() throws {
        let stream = DiscoveredLiveStream(
            streamID: "s1",
            wid: 101,
            title: "Docs",
            app: "Safari",
            port: 8765,
            url: "http://127.0.0.1:8765/?token=tok",
            lanURL: "http://192.168.1.20:8765/?token=tok",
            tailscaleURL: "http://100.64.0.9:8765/?token=tok",
            width: 1280,
            height: 800,
            viewers: 0,
            fps: 30,
            encodeP50Ms: 0.7,
            kbps: 1200,
            idle: false,
            interactive: true
        )

        let overTailscale = try XCTUnwrap(stream.preferredEndpoint(gatewayHost: "100.64.0.9"))
        XCTAssertEqual(overTailscale.wsURL.host, "100.64.0.9")

        let overMagicDNS = try XCTUnwrap(stream.preferredEndpoint(gatewayHost: "cristians-mac.tail123.ts.net"))
        XCTAssertEqual(overMagicDNS.wsURL.host, "100.64.0.9")

        let overLAN = try XCTUnwrap(stream.preferredEndpoint(gatewayHost: "192.168.1.20"))
        XCTAssertEqual(overLAN.wsURL.host, "192.168.1.20")
    }

    func testCandidateEndpointsOrderingTokensAndDeduplication() throws {
        let json = """
        {
          "stream_id": "rx-1",
          "wid": 42,
          "title": "Docs",
          "app": "Safari",
          "port": 64003,
          "url": "http://127.0.0.1:64003/?token=stream-tok",
          "lan_url": "http://192.168.1.101:64003/?token=stream-tok",
          "tailscale_url": "http://100.92.35.35:64003/?token=stream-tok",
          "proxy_ws_path": "/api/cua/stream/rx-1/ws",
          "width": 1280,
          "height": 800,
          "interactive": true
        }
        """
        let stream = try JSONDecoder().decode(DiscoveredLiveStream.self, from: Data(json.utf8))
        XCTAssertEqual(stream.proxyWSPath, "/api/cua/stream/rx-1/ws")

        let gatewayURL = try XCTUnwrap(URL(string: "http://100.92.35.35:7380"))
        let candidates = stream.candidateEndpoints(gatewayBaseURL: gatewayURL, gatewayToken: "phone-gw-tok")
        XCTAssertEqual(candidates.count, 3)

        // 1. Signed Gateway WS proxy first, using gatewayToken
        XCTAssertEqual(candidates[0].wsURL.absoluteString, "ws://100.92.35.35:7380/api/cua/stream/rx-1/ws?token=phone-gw-tok")
        XCTAssertEqual(candidates[0].token, "phone-gw-tok")
        XCTAssertEqual(candidates[0].makeWebSocketRequest().value(forHTTPHeaderField: "Authorization"), "Bearer phone-gw-tok")

        // 2. Direct Tailscale stream URL second, using stream token
        XCTAssertEqual(candidates[1].wsURL.absoluteString, "ws://100.92.35.35:64003/ws?token=stream-tok")
        XCTAssertEqual(candidates[1].token, "stream-tok")

        // 3. Direct LAN stream URL third, using stream token
        XCTAssertEqual(candidates[2].wsURL.absoluteString, "ws://192.168.1.101:64003/ws?token=stream-tok")
        XCTAssertEqual(candidates[2].token, "stream-tok")

        // HTTPS gateway upgrades proxy scheme to wss://
        let tlsGateway = try XCTUnwrap(URL(string: "https://mac.tail.ts.net:7380"))
        let tlsCandidates = stream.candidateEndpoints(gatewayBaseURL: tlsGateway, gatewayToken: "phone-gw-tok")
        XCTAssertEqual(tlsCandidates.first?.wsURL.absoluteString, "wss://mac.tail.ts.net:7380/api/cua/stream/rx-1/ws?token=phone-gw-tok")

        // Deduplication & direct fallback `url`
        var dupStream = stream
        dupStream.proxyWSPath = nil
        dupStream.lanURL = dupStream.tailscaleURL
        dupStream.url = "http://10.0.0.55:64003/?token=direct-tok"
        let deduped = dupStream.candidateEndpoints(gatewayBaseURL: gatewayURL, gatewayToken: "phone-gw-tok")
        XCTAssertEqual(deduped.count, 2)
        XCTAssertEqual(deduped[0].wsURL.absoluteString, "ws://100.92.35.35:64003/ws?token=stream-tok")
        XCTAssertEqual(deduped[1].wsURL.absoluteString, "ws://10.0.0.55:64003/ws?token=direct-tok")
    }

    @MainActor
    func testFailoverProgressionAndErrorSurfacing() throws {
        let proxy = try XCTUnwrap(LiveStreamEndpoint.parse("ws://100.92.35.35:7380/api/cua/stream/s1/ws?token=gw", title: "Safari"))
        let tailscale = try XCTUnwrap(LiveStreamEndpoint.parse("ws://100.92.35.35:64003/ws?token=st", title: "Safari"))
        let lan = try XCTUnwrap(LiveStreamEndpoint.parse("ws://192.168.1.101:64003/ws?token=st", title: "Safari"))

        let client = LiveStreamClient(
            endpoints: [proxy, tailscale, lan],
            connectTimeout: .seconds(30)
        )
        defer { client.disconnect() }

        client.connect()
        XCTAssertEqual(client.state, .connecting)
        XCTAssertEqual(client.activeEndpointIndex, 0)
        XCTAssertEqual(client.activeHostLabel, "100.92.35.35:7380")
        XCTAssertEqual(client.triedHosts, ["100.92.35.35:7380"])
        XCTAssertNil(client.lastErrorMessage)

        // Proxy fails before first stats -> immediately fails over to Tailscale direct
        client.handleAttemptFailure(conciseError: "Stream server unavailable (HTTP 502)", httpStatus: 502)
        XCTAssertEqual(client.state, .connecting)
        XCTAssertEqual(client.activeEndpointIndex, 1)
        XCTAssertEqual(client.activeHostLabel, "100.92.35.35:64003")
        XCTAssertEqual(client.lastErrorMessage, "Stream server unavailable (HTTP 502)")
        XCTAssertEqual(client.triedHosts, ["100.92.35.35:7380", "100.92.35.35:64003"])

        // Tailscale fails -> immediately fails over to LAN direct
        client.handleAttemptFailure(conciseError: "Connection timed out", httpStatus: nil)
        XCTAssertEqual(client.state, .connecting)
        XCTAssertEqual(client.activeEndpointIndex, 2)
        XCTAssertEqual(client.activeHostLabel, "192.168.1.101:64003")
        XCTAssertEqual(client.lastErrorMessage, "Connection timed out")
        XCTAssertEqual(client.triedHosts, ["100.92.35.35:7380", "100.92.35.35:64003", "192.168.1.101:64003"])

        // Final candidate fails -> transitions to .failed with real error & all tried hosts
        client.handleAttemptFailure(conciseError: "Connection refused", httpStatus: nil)
        XCTAssertEqual(client.state, .failed("Connection refused"))
        XCTAssertEqual(client.lastErrorMessage, "Connection refused")
        XCTAssertEqual(client.triedHosts, ["100.92.35.35:7380", "100.92.35.35:64003", "192.168.1.101:64003"])

        // 1-tap Retry resets cleanly back to candidate 0
        client.connect()
        XCTAssertEqual(client.state, .connecting)
        XCTAssertEqual(client.activeEndpointIndex, 0)
        XCTAssertEqual(client.activeHostLabel, "100.92.35.35:7380")
        XCTAssertNil(client.lastErrorMessage)
        XCTAssertEqual(client.triedHosts, ["100.92.35.35:7380"])
    }

    @MainActor
    func testConciseErrorDescriptionAndTokenRedaction() {
        let timeoutErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertEqual(LiveStreamClient.conciseErrorDescription(for: timeoutErr, httpStatus: nil), "Connection timed out")
        XCTAssertEqual(LiveStreamClient.conciseErrorDescription(for: timeoutErr, httpStatus: 404), "Stream not found (HTTP 404)")
        XCTAssertEqual(LiveStreamClient.conciseErrorDescription(for: timeoutErr, httpStatus: 401), "Unauthorized (HTTP 401)")

        let leakyErr = NSError(
            domain: "TestDomain",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Failed ws://100.92.35.35:7380/ws?token=secret123"]
        )
        let cleaned = LiveStreamClient.conciseErrorDescription(for: leakyErr, httpStatus: nil)
        XCTAssertFalse(cleaned.contains("secret123"))
    }
}
