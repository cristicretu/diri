import XCTest
@testable import DiriPhone

final class SteerAndFilesTests: XCTestCase {
    // MARK: - Media & File Link Parsing

    func testMarkdownParsesInlineVideoAndImageBlocks() {
        let md = """
        Here is the recording and before/after:

        ![Checkout demo](out/demo.mp4)
        ![After screenshot](<shots/after 1.png>)
        """
        let blocks = MarkdownBlock.parse(md)
        XCTAssertEqual(blocks.count, 3)
        if case let .media(alt, url, isVideo) = blocks[1] {
            XCTAssertEqual(alt, "Checkout demo")
            XCTAssertEqual(url, "out/demo.mp4")
            XCTAssertTrue(isVideo)
        } else {
            XCTFail("expected video media block, got \(blocks[1])")
        }
        if case let .media(alt, url, isVideo) = blocks[2] {
            XCTAssertEqual(alt, "After screenshot")
            XCTAssertEqual(url, "shots/after 1.png")
            XCTAssertFalse(isVideo)
        } else {
            XCTFail("expected image media block, got \(blocks[2])")
        }
    }

    func testLocalMarkdownLinksRewriteToDiriFileURLs() {
        let blocks = MarkdownBlock.parse("Open [the report](out/report.html) or [the clip](file:///tmp/demo.mp4) or [site](https://diri.sh).")
        guard case let .paragraph(text) = blocks.first else { return XCTFail("expected paragraph") }
        let links = text.runs.compactMap(\.link)
        XCTAssertEqual(links.count, 3)
        XCTAssertEqual(FileLinkParser.parseFileURL(links[0])?.path, "out/report.html")
        XCTAssertEqual(FileLinkParser.parseFileURL(links[1])?.path, "/tmp/demo.mp4")
        XCTAssertEqual(links[2].absoluteString, "https://diri.sh")
    }

    func testInlineCodeAndProseFileReferencesBecomeTappable() {
        let blocks = MarkdownBlock.parse("Saved `out/preview.html`, edited `src/app.swift:42`, and rendered demo.mp4. Not example.com/docs.")
        guard case let .paragraph(text) = blocks.first else { return XCTFail("expected paragraph") }
        let parsed = text.runs.compactMap { $0.link.flatMap(FileLinkParser.parseFileURL) }
        XCTAssertEqual(parsed.map(\.path), ["out/preview.html", "src/app.swift", "demo.mp4"])
        XCTAssertEqual(parsed[1].line, 42)
    }

    func testLocalhostURLDetection() {
        let local = FileLinkParser.parseLocalhostURL(URL(string: "http://localhost:3000/dashboard?tab=1")!)
        XCTAssertEqual(local?.port, 3000)
        XCTAssertEqual(local?.path, "/dashboard?tab=1")
        XCTAssertNil(FileLinkParser.parseLocalhostURL(URL(string: "https://example.com/foo")!))
    }

    func testFilePreviewKindClassification() {
        XCTAssertEqual(FilePreviewKind.classify(path: "out/demo.mp4"), .video)
        XCTAssertEqual(FilePreviewKind.classify(path: "clip.MOV"), .video)
        XCTAssertEqual(FilePreviewKind.classify(path: "out/mix.wav"), .audio)
        for name in ["a.ogg", "a.oga", "a.OPUS"] {
            XCTAssertEqual(FilePreviewKind.classify(path: name, playsOgg: true), .audio)
            XCTAssertEqual(FilePreviewKind.classify(path: name, playsOgg: false), .other)
        }
        XCTAssertEqual(FilePreviewKind.classify(path: "dist/index.html"), .html)
        XCTAssertEqual(FilePreviewKind.classify(path: "report.HTM"), .html)
        XCTAssertEqual(FilePreviewKind.classify(path: "shots/shot.png"), .image)
        XCTAssertEqual(FilePreviewKind.classify(path: "diagram.svg"), .svg)
        XCTAssertEqual(FilePreviewKind.classify(path: "spec.pdf"), .pdf)
        XCTAssertEqual(FilePreviewKind.classify(path: "README.md"), .markdown)
        XCTAssertEqual(FilePreviewKind.classify(path: "src/App.swift"), .code(language: "swift"))
        XCTAssertEqual(FilePreviewKind.classify(path: "archive.bin"), .other)
    }

    func testExtractOutputFilesFindsMediaAndHTML() {
        let output = """
        Rendered video -> /tmp/runs/demo.mp4
        Wrote HTML summary to out/report.html (12 KB)
        Screenshot: shots/after.png
        """
        let found = FileLinkParser.extractOutputFiles(from: output)
        XCTAssertEqual(found, ["/tmp/runs/demo.mp4", "out/report.html", "shots/after.png"])
    }

    // MARK: - Protocol & Steer Wire Encoding

    func testDecodesSteerOkQueueHeldSpeedAndQueuedSteerFlag() throws {
        let sessionJSON = """
        {
          "id": "t-1",
          "kind": {"codex": {}},
          "cwd": "/repo",
          "projectID": "p-1",
          "title": "Test",
          "status": {"working": {}},
          "createdAt": 1000,
          "updatedAt": 2000,
          "pinned": false,
          "surface": "chat",
          "model": {"id": "gpt-5.6", "label": "GPT-5.6", "effort": "high", "speed": "priority"},
          "steerOk": false,
          "queueHeld": true
        }
        """
        let session = try JSONDecoder().decode(SessionRecord.self, from: Data(sessionJSON.utf8))
        XCTAssertEqual(session.steerOk, false)
        XCTAssertEqual(session.queueHeld, true)
        XCTAssertEqual(session.model?.speed, "priority")

        let msgJSON = """
        {
          "id": "q-1",
          "role": "user",
          "text": "Stop and check logs",
          "state": "queued",
          "steer": true,
          "attachments": [
            {"name": "demo.mp4", "kind": "video", "mime": "video/mp4", "url": "/api/session/t-1/attachment/q-1/0"}
          ]
        }
        """
        let msg = try JSONDecoder().decode(ChatMessage.self, from: Data(msgJSON.utf8))
        XCTAssertTrue(msg.isQueued)
        XCTAssertTrue(msg.isSteeringNext)
        XCTAssertEqual(msg.attachments?.first?.isVideo, true)
        XCTAssertEqual(msg.attachments?.first?.isImage, false)
    }

    func testSendModeSteerAndQueuedControlsHitExpectedRoutes() async throws {
        let recorder = RequestRecorder()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingProtocol.self]
        RecordingProtocol.handler = { req in
            recorder.record(req)
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (res, Data("{\"ok\":true}".utf8))
        }
        defer { RecordingProtocol.handler = nil }

        let client = DiriClient(endpoint: DiriClient.Endpoint(baseURL: URL(string: "http://127.0.0.1:7380")!, token: "tok"), configuration: config)
        try await client.sendMessage("Redirect now", to: "t-1", id: "m-1", mode: .steer)
        try await client.steerQueued("q-1", sessionID: "t-1")
        try await client.editQueued("q-1", text: "New prompt", sessionID: "t-1")
        try await client.setModel("gpt-5.6", effort: "high", speed: "priority", sessionID: "t-1")

        let captured = recorder.all()
        XCTAssertEqual(captured.count, 4)
        XCTAssertEqual(captured[0].path, "/api/session/t-1/send")
        XCTAssertEqual(captured[0].json["mode"] as? String, "steer")
        XCTAssertEqual(captured[1].path, "/api/session/t-1/steer")
        XCTAssertEqual(captured[1].json["messageId"] as? String, "q-1")
        XCTAssertNil(captured[1].json["force"])
        XCTAssertEqual(captured[2].path, "/api/session/t-1/edit-queued")
        XCTAssertEqual(captured[2].json["text"] as? String, "New prompt")
        XCTAssertEqual(captured[3].path, "/api/session/t-1/model")
        XCTAssertEqual(captured[3].json["speed"] as? String, "priority")

        // Session IDs with underscores or slashes must not be double-percent-encoded.
        let fileRoute = client.sessionFileRoute(sessionID: "s_media", path: "out/demo.mp4")
        XCTAssertFalse(fileRoute.contains("%25"), "route double-encoded: \(fileRoute)")
        XCTAssertTrue(fileRoute.contains("/api/session/s%5Fmedia/file?path=out/demo.mp4"), fileRoute)
        XCTAssertFalse(fileRoute.contains("message="), fileRoute)
        let tapped = client.sessionFileRoute(sessionID: "t-1", path: "shot.png", messageID: "m-1")
        XCTAssertEqual(tapped, "/api/session/t%2D1/file?message=m-1&path=shot.png")
    }
}

private final class RequestRecorder: @unchecked Sendable {
    struct Entry { let path: String; let json: [String: Any] }
    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(_ request: URLRequest) {
        let path = request.url?.path ?? ""
        let data: Data
        if let body = request.httpBody {
            data = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            var buf = Data()
            let chunk = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            defer { chunk.deallocate(); stream.close() }
            while stream.hasBytesAvailable {
                let n = stream.read(chunk, maxLength: 4096)
                if n <= 0 { break }
                buf.append(chunk, count: n)
            }
            data = buf
        } else {
            data = Data()
        }
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        lock.withLock { entries.append(Entry(path: path, json: json)) }
    }

    func all() -> [Entry] { lock.withLock { entries } }
}

private final class RecordingProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        let (res, data) = handler(request)
        client?.urlProtocol(self, didReceive: res, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
