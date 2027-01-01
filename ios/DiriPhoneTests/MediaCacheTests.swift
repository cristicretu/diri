import XCTest
@testable import DiriPhone

/// An agent writes a new video or picture over the old one: the phone must show the new one.
@MainActor
final class MediaCacheTests: XCTestCase {
    private var client: DiriClient!

    override func setUp() async throws {
        FileMac.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FileMac.self]
        client = DiriClient(endpoint: .init(baseURL: URL(string: "http://file-mac:7380")!, token: "t"), configuration: configuration)
    }

    private func open(_ cache: SessionMediaCache) async throws -> String {
        let route = client.sessionFileRoute(sessionID: "s", path: "out/demo.mp4")
        return String(decoding: try Data(contentsOf: try await cache.localFile(client: client, route: route, ext: "mp4")), as: UTF8.self)
    }

    func testAVideoWrittenOverTheOldOneIsDownloadedAgain() async throws {
        let cache = SessionMediaCache()
        FileMac.file = .init(data: Data("first".utf8), etag: "\"1\"")
        var got = try await open(cache)
        XCTAssertEqual(got, "first")
        got = try await open(cache)
        XCTAssertEqual(got, "first")
        XCTAssertEqual(FileMac.downloads, 1, "the same file came twice")

        FileMac.file = .init(data: Data("again".utf8), etag: "\"2\"") // as long as the first
        got = try await open(cache)
        XCTAssertEqual(got, "again")
        XCTAssertEqual(FileMac.downloads, 2)
    }

    func testAnOlderMacIsAskedForTheSize() async throws {
        let cache = SessionMediaCache()
        FileMac.file = .init(data: Data("first".utf8), etag: nil)
        _ = try await open(cache)
        _ = try await open(cache)
        XCTAssertEqual(FileMac.downloads, 1)
        FileMac.file = .init(data: Data("the second".utf8), etag: nil)
        let got = try await open(cache)
        XCTAssertEqual(got, "the second")
    }

    func testWhatIsHereStillOpensWithoutTheMac() async throws {
        let cache = SessionMediaCache()
        FileMac.file = .init(data: Data("first".utf8), etag: "\"1\"")
        _ = try await open(cache)
        FileMac.file = nil
        var got = try await open(cache)
        XCTAssertEqual(got, "first")
        FileMac.silent = true
        let route = client.sessionFileRoute(sessionID: "s", path: "out/demo.mp4")
        let changed = await client.fileChanged(route: route, since: "\"1\"", limit: .milliseconds(200))
        XCTAssertFalse(changed)
        FileMac.silent = false
        FileMac.file = .init(data: Data("later".utf8), etag: "\"2\"")
        got = try await open(cache)
        XCTAssertEqual(got, "later")
    }

    func testEveryBlockOfAFileShowsTheNewPicture() async throws {
        FileMac.file = .init(data: Self.png(.red), etag: "\"1\"")
        let path = "out/\(UUID().uuidString).png"
        let old = MediaBlockView()
        old.configure(alt: "", url: path, isVideo: false, sessionID: "s", client: client)
        try await wait { Self.picture(old) != nil }
        let first = Self.picture(old)

        FileMac.file = .init(data: Self.png(.blue), etag: "\"2\"")
        let new = MediaBlockView()
        new.configure(alt: "", url: path, isVideo: false, sessionID: "s", client: client)
        XCTAssertTrue(Self.picture(new) === first, "the last picture stays up while the Mac is asked")
        try await wait { Self.picture(new) !== first && Self.picture(old) !== first }
        XCTAssertTrue(Self.picture(new) === Self.picture(old))
        XCTAssertEqual(FileMac.downloads, 2)

        // Nothing new in the chat, only the old block tapped.
        let second = Self.picture(old)
        FileMac.file = .init(data: Self.png(.green), etag: "\"3\"")
        _ = old.perform(NSSelectorFromString("tapped"))
        try await wait { Self.picture(old) !== second }
    }

    func testAudioIsARowWithItsNameAndWaitsForATap() async throws {
        FileMac.file = .init(data: Data("sound".utf8), etag: "\"1\"")
        let before = FileMac.downloads
        let view = MediaBlockView()
        view.configure(alt: "The mix", url: "out/\(UUID().uuidString).wav", isVideo: false, sessionID: "s", client: client)
        let box = try XCTUnwrap(view.subviews.first { $0.accessibilityIdentifier == "inline-audio" })
        XCTAssertEqual(box.accessibilityLabel, "Play audio The mix")
        XCTAssertEqual(view.height(320), MediaBlockView.audioHeight)
        XCTAssertLessThan(view.height(320), MediaBlockView.height(for: 320, url: "out/shot.png", hasCaption: false))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(FileMac.downloads, before, "nothing is fetched for a file nobody played")

        var opened = ""
        view.onOpen = { url, _ in opened = url }
        _ = view.perform(NSSelectorFromString("tapped"))
        XCTAssertTrue(opened.hasSuffix(".wav"))
        // A play button only where a tap plays it.
        for name in ["a.ogg", "a.oga", "a.opus"] {
            view.configure(alt: "", url: name, isVideo: false, sessionID: "s", client: nil)
            XCTAssertEqual(view.height(320), MediaBlockView.audioHeight)
            XCTAssertEqual(box.accessibilityLabel, "\(FilePreviewKind.classify(path: name) == .audio ? "Play audio" : "Open file") \(name)")
        }
        // The same block, used for a picture next.
        view.configure(alt: "", url: "out/shot.png", isVideo: false, sessionID: "s", client: nil)
        XCTAssertNotNil(Self.box(view))
        XCTAssertGreaterThan(view.height(320), MediaBlockView.audioHeight)
    }

    private func wait(_ done: () -> Bool) async throws {
        for _ in 0 ..< 200 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("still the old picture after 4 seconds")
    }

    private static func box(_ view: MediaBlockView) -> UIView? {
        view.subviews.first { $0.accessibilityIdentifier == "inline-image" }
    }

    private static func picture(_ view: MediaBlockView) -> UIImage? {
        (box(view)?.subviews.first as? UIImageView)?.image
    }

    private static func png(_ color: UIColor) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData {
            color.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }
}

/// A Mac with one file. `file = nil`: it is away. `silent`: it never answers.
private final class FileMac: URLProtocol {
    struct File { var data: Data, etag: String? }
    nonisolated(unsafe) static var file: File?
    nonisolated(unsafe) static var silent = false
    nonisolated(unsafe) static var downloads = 0
    static func reset() { file = nil; silent = false; downloads = 0 }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        if Self.silent { return }
        guard let file = Self.file else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let probe = request.value(forHTTPHeaderField: "Range") == "bytes=0-0"
        if !probe { Self.downloads += 1 }
        var headers = ["X-Diri-File-Size": "\(file.data.count)"]
        headers["ETag"] = file.etag
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: probe ? 206 : 200, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: probe ? file.data.prefix(1) : file.data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
