@testable import DiriPhone
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Sharing from another app, from what was given to what the Mac got.
@MainActor
final class ShareTests: XCTestCase {
    private var root: URL!
    private var box: ShareBox!
    private var models: [AppModel] = []
    private let gateway = Gateway(id: "g", name: "Studio", endpoint: FakeMac.endpoint)
    private static let able = ["messages", "models", "sendOnce", "upload", "uploadFiles"]

    override func setUp() async throws {
        FakeMac.reset()
        FakeMac.features = Self.able
        FakeMac.on("/api/models") { _, _ in
            (200, #"{"models":[{"id":"gone","label":"Gone","provider":"openai","available":false},{"id":"opus","label":"Opus","provider":"claude","efforts":["high"]}]}"#)
        }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        box = ShareBox(root: root.appendingPathComponent("share", isDirectory: true))
        UserDefaults.standard.removeObject(forKey: ChatStore.Unsent.key)
    }

    override func tearDown() async throws {
        models.forEach { $0.setActive(false) }
        models = []
        FakeMac.reset()
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removeObject(forKey: ChatStore.Unsent.key)
    }

    private func until(_ what: String, timeout: TimeInterval = 5, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !done() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func leave(_ text: String = "look at this", chat: String? = "s_a", start: ShareItem.Start? = nil, isDraft: Bool = false,
                       files: [(String, Data)] = [], gateway: String = "g") throws -> ShareItem {
        let key = try box.begin()
        var item = ShareItem(key: key, gateway: gateway, chat: chat, start: start, isDraft: isDraft, text: text)
        for (index, file) in files.enumerated() {
            try file.1.write(to: box.folder(key).appendingPathComponent("\(index).file"))
            item.files.append(.init(stored: "\(index).file", name: file.0, isPicture: false))
        }
        return try box.commit(item)
    }

    private func left() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: box.root.path)) ?? [] }

    // MARK: - What was shared

    func testWordsAndLinksBecomeOneMessage() {
        let page = URL(string: "https://example.com/a")!
        XCTAssertEqual(SharedContent(links: [page], caption: "A page").message("Read this "), "Read this\n\nA page\nhttps://example.com/a")
        XCTAssertEqual(SharedContent(texts: ["A quote"]).message(""), "A quote")
        XCTAssertEqual(SharedContent(texts: ["See https://example.com/a"], links: [page]).message(""), "See https://example.com/a", "the link came twice")
        XCTAssertEqual(SharedContent(files: [.init(stored: "0.file", name: "a.pdf", isPicture: false)]).message(""), "")
    }

    func testReadsWhatOtherAppsGive() async throws {
        let key = try box.begin(), pdf = root.appendingPathComponent("Report.pdf")
        try Data("%PDF-1.4 x".utf8).write(to: pdf)
        let item = NSExtensionItem()
        item.attributedContentText = NSAttributedString(string: "A page")
        item.attachments = [
            NSItemProvider(object: URL(string: "https://example.com/a")! as NSURL),
            NSItemProvider(object: "Some words" as NSString),
            try XCTUnwrap(NSItemProvider(contentsOf: pdf)),
        ]
        let content = await SharedReader.read([item], box: box, key: key)
        XCTAssertEqual(content.links.map(\.absoluteString), ["https://example.com/a"])
        XCTAssertEqual(content.texts, ["Some words"])
        XCTAssertEqual(content.caption, "A page")
        XCTAssertEqual(content.files.map(\.name), ["Report.pdf"])
        XCTAssertEqual(content.problems, [])
        let stored = try XCTUnwrap(content.files.first)
        XCTAssertEqual(try Data(contentsOf: box.url(stored, in: key)), Data("%PDF-1.4 x".utf8))
    }

    func testAPictureIsMadeSmallAndKeepsItsOrientation() throws {
        let photo = root.appendingPathComponent("IMG_1.jpeg")
        try write(width: 4032, height: 3024, orientation: 6, type: .jpeg, to: photo)
        let key = try box.begin()
        let file = try SharedReader.store(photo, name: "IMG_1", type: .jpeg, index: 0, folder: box.folder(key))
        XCTAssertEqual(file, .init(stored: "0.jpg", name: "IMG_1.jpeg", isPicture: true))
        XCTAssertEqual(try size(box.url(file, in: key)), CGSize(width: 1500, height: 2000), "turned upright and at most 2000 px")
    }

    func testAPictureWithClearPartsStaysPNG() throws {
        let logo = root.appendingPathComponent("logo.png")
        try write(width: 300, height: 200, clear: true, type: .png, to: logo)
        let key = try box.begin()
        let file = try SharedReader.store(logo, name: nil, type: .png, index: 2, folder: box.folder(key))
        XCTAssertEqual(file.stored, "2.png")
        XCTAssertEqual(try size(box.url(file, in: key)), CGSize(width: 300, height: 200), "a small one is not made larger")
    }

    func testFilesThatCantGoSayWhy() throws {
        let big = root.appendingPathComponent("big.zip"), empty = root.appendingPathComponent("empty.txt")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(ShareBox.largestFile) + 1)
        try handle.close()
        try Data().write(to: empty)
        let key = try box.begin(), folder = box.folder(key)
        func problem(_ url: URL) -> String? {
            do { _ = try SharedReader.store(url, name: nil, type: nil, index: 0, folder: folder); return nil } catch {
                return (error as? SharedReader.Problem)?.words
            }
        }
        XCTAssertEqual(problem(big), "big.zip is over 12 MB, too large to share.")
        XCTAssertEqual(problem(empty), "empty.txt is empty.")
        XCTAssertEqual(problem(folder), "\(folder.lastPathComponent) is a folder. Share the files in it.")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "a refused file was copied")
    }

    private func write(width: Int, height: Int, orientation: Int = 1, clear: Bool = false, type: UTType, to url: URL) throws {
        let alpha: CGImageAlphaInfo = clear ? .premultipliedLast : .noneSkipLast
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue))
        context.setFillColor(CGColor(red: 0.9, green: 0.4, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        let to = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(to, try XCTUnwrap(context.makeImage()), [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(to))
    }

    private func size(_ url: URL) throws -> CGSize {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil)), image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return CGSize(width: image.width, height: image.height)
    }

    // MARK: - Kept on this iPhone

    func testASheetThatNeverFinishedLeavesNothing() throws {
        let old = try box.begin(now: .now - 25 * 3600), open = try box.begin()
        XCTAssertEqual(box.items(), [])
        box.sweep()
        XCTAssertEqual(left(), [open], "\(old) should be gone, and only that")
    }

    func testAnItemOnceSentCantComeBack() throws {
        let item = try leave()
        XCTAssertEqual(box.items(), [item])
        box.remove(item.key)
        XCTAssertThrowsError(try box.write(item))
        XCTAssertEqual(left(), [])
    }

    func testNothingInTheAppGroupIsSecret() throws {
        _ = try leave()
        var catalog = ShareCatalog(macs: [mac()])
        catalog.last = .init(gateway: "g", chat: "s_a")
        catalog.save(box)
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)) where !url.hasDirectoryPath {
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            XCTAssertFalse(text.contains("token") || text.contains("fake-mac"), url.lastPathComponent)
        }
    }

    // MARK: - Where it can go

    private func mac(_ rows: [String] = [FakeMac.row("s_a", "A"), FakeMac.row("s_b", "B")], features: [String]? = nil) -> ShareCatalog.Mac {
        let sessions = rows.compactMap { try? JSONDecoder().decode(SessionRecord.self, from: Data($0.utf8)) }
        return .init(id: "g", name: "Studio", sessions: sessions, projects: [Project(id: "/c/app", name: "app", root: "/c/app")], features: Set(features ?? Self.able))
    }

    func testListsOpenChatsAndFolders() {
        let terminal = FakeMac.row("s_t", "T").replacingOccurrences(of: #","surface":"chat""#, with: "")
        let mac = mac([FakeMac.row("s_a", "A"), terminal, FakeMac.row("s_c", " ")])
        XCTAssertEqual(mac.chats.map(\.id).sorted(), ["s_a", "s_c"], "only chats take a message")
        XCTAssertEqual(mac.chats.first { $0.id == "s_c" }?.title, "app", "a chat without a title is its folder")
        XCTAssertEqual(mac.folders, [.init(path: "/c/app", name: "app")])
    }

    func testACatalogKeepsOnlyPairedMacs() {
        var catalog = ShareCatalog(macs: [mac()])
        catalog.last = .init(gateway: "g", folder: "/c/app")
        catalog.save(box)
        XCTAssertEqual(ShareCatalog.load(box), catalog)
        XCTAssertEqual(ShareCatalog.load(box).keeping([]), ShareCatalog())
        try? Data(#"{"schemaVersion":7}"#.utf8).write(to: ShareCatalog.url(in: box))
        XCTAssertEqual(ShareCatalog.load(box), ShareCatalog())
    }

    // MARK: - Sending

    /// Counts what a Mac that knows `sendOnce` would take.
    private final class Uploads: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        var names: [String] { lock.withLock { list } }
        func take(_ request: URLRequest) -> Int {
            let name = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "name" }?.value
            return lock.withLock { list.append(name ?? "-"); return list.count }
        }
    }

    private func uploads() -> Uploads {
        let uploads = Uploads()
        FakeMac.on("/api/upload") { request, _ in (200, #"{"id":"up_\#(uploads.take(request))"}"#) }
        return uploads
    }

    func testAFileGoesUpOnceAndTheMessageKeepsItsID() async throws {
        let uploads = uploads(), item = try leave(files: [("a+b c.csv", Data("1,2".utf8))])
        FakeMac.fail("/api/session/s_a/send", times: 1, status: 0)
        let first = await ShareDelivery.deliver(item, box: box, client: FakeMac.client())
        XCTAssertEqual(first, .waiting, "no answer is not a no")
        let kept = try XCTUnwrap(box.items().first)
        XCTAssertEqual(kept.files.first?.upload, "up_1")
        let second = await ShareDelivery.deliver(kept, box: box, client: FakeMac.client())
        XCTAssertEqual(second, .sent(session: "s_a"))
        XCTAssertEqual(uploads.names, ["a+b c.csv"])
        let sent = FakeMac.bodies("/api/session/s_a/send")
        XCTAssertEqual(sent.compactMap { $0["id"] as? String }, [item.id, item.id], "a second try under another id would be a second message")
        XCTAssertEqual(sent.last?["attachments"] as? [String], ["up_1"])
    }

    func testAnUploadTheMacClearedGoesUpAgain() async throws {
        let uploads = uploads()
        var item = try leave(files: [("a.csv", Data("1".utf8))])
        item.files[0].upload = "long-gone"
        try box.write(item)
        FakeMac.fail("/api/session/s_a/send", times: 1, status: 400)
        let outcome = await ShareDelivery.deliver(item, box: box, client: FakeMac.client())
        XCTAssertEqual(outcome, .sent(session: "s_a"))
        XCTAssertEqual(uploads.names.count, 1)
        XCTAssertEqual(FakeMac.bodies("/api/session/s_a/send").last?["attachments"] as? [String], ["up_1"])
    }

    func testANewChatStartsAsTheNewPageWould() async throws {
        FakeMac.on("/api/spawn") { _, _ in (200, FakeMac.row("s_new", "New")) }
        let item = try leave(chat: nil, start: .init(folder: "/c/app", model: "gone", effort: "low", permission: "ask"))
        let outcome = await ShareDelivery.deliver(item, box: box, client: FakeMac.client())
        XCTAssertEqual(outcome, .sent(session: "s_new"))
        let body = try XCTUnwrap(FakeMac.bodies("/api/spawn").first)
        XCTAssertEqual(body["id"] as? String, item.id)
        XCTAssertEqual(body["kind"] as? String, "claude-code")
        XCTAssertEqual(body["model"] as? String, "opus", "the chosen model isn't there any more")
        XCTAssertEqual(body["permMode"] as? String, "ask")
        XCTAssertNil(body["effort"])
        // The answer got lost, and the Mac was restarted meanwhile.
        FakeMac.on("/api/spawn") { _, _ in (409, #"{"error":"already started"}"#) }
        let again = await ShareDelivery.deliver(item, box: box, client: FakeMac.client())
        XCTAssertEqual(again, .sent(session: nil))
    }

    /// The Mac answers "unknown agent" to a kind it has no name for.
    func testEveryModelStartsAsAKindTheMacKnows() throws {
        let known: Set = ["claude-code", "codex", "gemini", "grok"]
        for provider in ["claude", "openai", "codex", "gemini", "grok", "acp"] {
            let model = try JSONDecoder().decode(DiriClient.Model.self, from: Data(#"{"id":"m","label":"M","provider":"\#(provider)"}"#.utf8))
            XCTAssertTrue(known.contains(model.chatKind), "\(provider) starts as \(model.chatKind)")
        }
    }

    func testOutcomes() {
        XCTAssertEqual(ShareDelivery.outcome(of: DiriClient.Failure.unauthorized), .unpaired)
        XCTAssertEqual(ShareDelivery.outcome(of: DiriClient.Failure.http(404, "This chat was closed.")), .refused("This chat was closed."))
        for error: Error in [DiriClient.Failure.http(429, ""), DiriClient.Failure.http(503, "busy"), DiriClient.Failure.daemonUnreachable(""), URLError(.timedOut)] {
            XCTAssertEqual(ShareDelivery.outcome(of: error), .waiting, "\(error)")
        }
    }

    // MARK: - The sheet

    private func sheet(_ content: SharedContent = .init(texts: ["Some words"]), target: ShareCatalog.Target? = nil) async -> ShareModel {
        var catalog = ShareCatalog.load(box)
        catalog.last = target
        catalog.save(box)
        let model = ShareModel(box: box, gateways: [gateway], transport: FakeMac.configuration())
        await model.open { _, _ in content }
        return model
    }

    func testSendsAndLeavesNothingBehind() async throws {
        let model = await sheet()
        XCTAssertFalse(model.canSend, "nothing is chosen the first time")
        XCTAssertEqual(model.macs.first?.name, "Studio")
        model.target = .init(gateway: "g", chat: "s_a")
        model.line = "What is this?"
        await model.send()
        XCTAssertEqual(model.phase, .done)
        XCTAssertEqual(FakeMac.bodies("/api/session/s_a/send").last?["text"] as? String, "What is this?\n\nSome words")
        XCTAssertEqual(left(), [])
        let next = await sheet(target: ShareCatalog.load(box).last)
        XCTAssertEqual(next.chat?.title, "A", "the chat of the last share")
    }

    func testAMacThatDoesntAnswerKeepsTheShare() async throws {
        _ = await sheet() // the list from when it answered
        FakeMac.fail("/api/health", times: 100, status: 0)
        let model = await sheet(target: .init(gateway: "g", chat: "s_a"))
        XCTAssertEqual(model.note, "Studio isn’t answering. diri will send this when you next open it.")
        await model.send()
        XCTAssertEqual(model.phase, .kept("Studio isn’t answering. diri will send this when you next open it."))
        XCTAssertEqual(box.items().map(\.text), ["Some words"])
        XCTAssertEqual(box.items().map(\.isDraft), [false])
    }

    func testANoStaysOnTheSheet() async throws {
        let model = await sheet(target: .init(gateway: "g", chat: "s_a"))
        FakeMac.fail("/api/session/s_a/send", times: 1, status: 400)
        await model.send()
        XCTAssertEqual(model.phase, .editing)
        XCTAssertEqual(model.note, "busy")
        await model.send()
        XCTAssertEqual(model.phase, .done)
        XCTAssertEqual(left(), [])
    }

    func testAChatThatAsksGetsNoMessage() async throws {
        FakeMac.sessions = [FakeMac.row("s_a", "A").replacingOccurrences(of: #""pinned""#, with: #""approval":{"id":"ap","title":"Run a command"},"pinned""#)]
        let model = await sheet(target: .init(gateway: "g", chat: "s_a"))
        XCTAssertTrue(model.mustWait)
        XCTAssertFalse(model.canSend)
        model.saveDraft()
        XCTAssertEqual(model.phase, .done)
        XCTAssertEqual(box.items().map(\.isDraft), [true])
    }

    func testAnOlderMacIsNotOfferedFiles() async throws {
        FakeMac.features = Self.able.filter { $0 != "uploadFiles" }
        let model = await sheet(.init(files: [.init(stored: "0.file", name: "a.pdf", isPicture: false)]), target: .init(gateway: "g", chat: "s_a"))
        XCTAssertEqual(model.note, "Update diri on Studio to share files that aren’t pictures.")
        XCTAssertFalse(model.canSend)
        FakeMac.features = ["messages", "models"]
        let old = await sheet()
        XCTAssertEqual(old.macs, [], "without sendOnce a share could arrive twice")
    }

    func testClosedChatsAreNotRemembered() async throws {
        let model = await sheet(target: .init(gateway: "g", chat: "s_gone"))
        XCTAssertNil(model.target)
    }

    func testCancellingLeavesNothing() async throws {
        let model = await sheet()
        XCTAssertEqual(left().count, 1)
        model.discard()
        XCTAssertEqual(left(), [])
    }

    func testNothingPairedAndNothingShared() async {
        let unpaired = ShareModel(box: box, gateways: [], transport: FakeMac.configuration())
        await unpaired.open { _, _ in SharedContent(texts: ["x"]) }
        XCTAssertEqual(unpaired.phase, .unusable("Open diri and connect your Mac first."))
        let empty = await sheet(.init(problems: ["empty.txt is empty."]))
        XCTAssertEqual(empty.phase, .unusable("empty.txt is empty."))
    }

    // MARK: - Picked up by the app

    private func app() -> (ShareInbox, AppModel, ChatRegistry) {
        let store = MemoryStore()
        GatewayStore.save([gateway], to: store)
        let model = AppModel(store: store, transport: FakeMac.configuration())
        model.firstRetry = .milliseconds(200)
        model.backstopInterval = .seconds(60)
        models.append(model)
        let chats = ChatRegistry(), inbox = ShareInbox(box: box, chats: chats)
        inbox.retry = .milliseconds(100)
        return (inbox, model, chats)
    }

    func testTheAppSendsWhatWasKept() async throws {
        let item = try leave()
        let (inbox, model, _) = app()
        inbox.look(model)
        inbox.look(model) // opened, and in front at once
        try await until("the message") { FakeMac.accepted("/api/session/s_a/send") > 0 }
        try await until("the folder to go") { left().isEmpty }
        XCTAssertEqual(Set(FakeMac.bodies("/api/session/s_a/send").compactMap { $0["id"] as? String }), [item.id])
        XCTAssertEqual(FakeMac.accepted("/api/session/s_a/send"), 1)
    }

    func testItWaitsForTheMac() async throws {
        _ = try leave(chat: nil, start: .init(folder: "/c/app"))
        FakeMac.on("/api/spawn") { _, _ in (200, FakeMac.row("s_new", "New")) }
        FakeMac.fail("/api/health", times: 4, status: 0)
        let (inbox, model, _) = app()
        inbox.look(model)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(box.items().count, 1)
        try await until("the new chat", timeout: 15) { FakeMac.bodies("/api/spawn").count == 1 }
        try await until("the folder to go") { left().isEmpty }
    }

    func testAShareToAClosedChatGoesToTheNewPage() async throws {
        let item = try leave("for a chat that is gone", chat: "s_gone")
        let (inbox, model, _) = app()
        inbox.look(model)
        try await until("the words") { !inbox.words().isEmpty }
        let words = try XCTUnwrap(inbox.words().first)
        XCTAssertEqual(words.text, "for a chat that is gone")
        XCTAssertEqual(words.problem, "The chat you shared this to was closed.")
        XCTAssertNotEqual(box.items().first?.id, item.id)
        inbox.took(words)
        XCTAssertEqual(inbox.words(), [])
        XCTAssertEqual(left(), [])
    }

    func testADraftWaitsInItsChat() async throws {
        _ = try leave("finish this later", isDraft: true, files: [("a.csv", Data("1".utf8))])
        let (inbox, model, chats) = app()
        try await until("the list") { model.sessions.count == 2 }
        inbox.look(model)
        try await until("the draft") { chats.store(for: "s_a", model: model).draft == "finish this later" }
        XCTAssertEqual(FakeMac.accepted("/api/session/s_a/send"), 0)
        let file = try XCTUnwrap(inbox.files(.chat("s_a")).first)
        XCTAssertEqual(file.name, "a.csv")
        XCTAssertEqual(inbox.files(.new), [])
        inbox.look(model)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(chats.store(for: "s_a", model: model).draft, "finish this later", "the words came twice")
        inbox.done(file.url)
        XCTAssertEqual(left(), [])
    }

    func testUnpairingTakesItsSharesAlong() throws {
        _ = try leave(gateway: "other")
        let mine = try leave()
        let (inbox, _, _) = app()
        inbox.forget(gatewaysExcept: ["g"])
        XCTAssertEqual(box.items(), [mine])
    }
}
