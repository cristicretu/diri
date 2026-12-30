import UniformTypeIdentifiers
import XCTest
@testable import DiriPhone

/// Pasting into the message field, as the edit menu and ⌘V do it. Runs on the
/// simulator's own pasteboard: `UITextView` reads no other.
@MainActor
final class ComposerPasteTests: XCTestCase {
    private var window: UIWindow!
    private var composer: ComposerView!
    private var field: ComposerField!
    private var uploads: [Data] = []
    private let paste = #selector(UIResponderStandardEditActions.paste(_:))

    override func setUp() async throws {
        UIPasteboard.general.items = []
        composer = ComposerView(kind: .chat)
        composer.frame = CGRect(x: 0, y: 100, width: 360, height: 200)
        composer.upload = { [unowned self] data in
            uploads.append(data)
            return "up_\(uploads.count)"
        }
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(composer)
        window.makeKeyAndVisible()
        field = try XCTUnwrap(Self.find(ComposerField.self, in: composer))
        composer.focus()
    }

    override func tearDown() async throws {
        UIPasteboard.general.items = []
        window.isHidden = true
        window = nil
        composer = nil
        field = nil
        uploads = []
    }

    func testAPictureIsOfferedOnlyWhereItCanBeAttached() {
        UIPasteboard.general.image = Self.picture()
        XCTAssertFalse(field.canPerformAction(paste, withSender: nil), "an older Mac takes no pictures")
        composer.canAttach = true
        XCTAssertTrue(field.canPerformAction(paste, withSender: nil))
    }

    func testNothingToPasteIsNotOffered() {
        composer.canAttach = true
        XCTAssertFalse(field.canPerformAction(paste, withSender: nil))
    }

    func testOtherActionsAreUnchanged() {
        composer.canAttach = true
        UIPasteboard.general.image = Self.picture()
        XCTAssertFalse(field.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil), "nothing is selected")
    }

    func testPastingAPictureAttachesIt() async throws {
        composer.canAttach = true
        UIPasteboard.general.image = Self.picture()
        field.paste(nil)
        try await attached(1)
        XCTAssertNotNil(UIImage(data: try XCTUnwrap(uploads.first)))
        XCTAssertEqual(composer.text, "")
    }

    func testPastingSeveralPicturesAttachesAsManyAsThePickerTakes() async throws {
        composer.canAttach = true
        UIPasteboard.general.images = (0..<6).map { _ in Self.picture() }
        field.paste(nil)
        try await attached(4)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(composer.attachments.count, 4)
    }

    func testAnOlderMacIgnoresAPastedPicture() async throws {
        UIPasteboard.general.image = Self.picture()
        field.paste(nil)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(uploads.isEmpty)
        XCTAssertEqual(composer.text, "")
    }

    func testTextStillPastesAsText() async throws {
        for canAttach in [false, true] {
            composer.canAttach = canAttach
            composer.text = ""
            UIPasteboard.general.string = "plain words"
            XCTAssertTrue(field.canPerformAction(paste, withSender: nil))
            field.paste(nil)
            try await until { self.composer.text == "plain words" }
        }
        XCTAssertTrue(uploads.isEmpty)
    }

    func testAPictureWithWordsKeepsBoth() async throws {
        composer.canAttach = true
        UIPasteboard.general.items = [[UTType.png.identifier: Self.png, UTType.utf8PlainText.identifier: "a caption"]]
        field.paste(nil)
        try await attached(1)
        try await until { self.composer.text == "a caption" }
    }

    func testAPictureWithWordsPastesTheWordsOnAnOlderMac() async throws {
        UIPasteboard.general.items = [[UTType.png.identifier: Self.png, UTType.utf8PlainText.identifier: "a caption"]]
        XCTAssertTrue(field.canPerformAction(paste, withSender: nil))
        field.paste(nil)
        try await until { self.composer.text == "a caption" }
        XCTAssertTrue(uploads.isEmpty)
    }

    /// Safari's Copy on a picture puts its address beside it.
    func testAPictureWithItsAddressPastesOnlyThePicture() async throws {
        composer.canAttach = true
        let address = URL(string: "https://diri.sh/shot.png")!
        UIPasteboard.general.items = [[UTType.png.identifier: Self.png, UTType.url.identifier: address]]
        field.paste(nil)
        try await attached(1)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(composer.text, "")
    }

    func testWordsCopiedAsAnotherItemPasteToo() async throws {
        composer.canAttach = true
        let picture = [UTType.png.identifier: Self.png], words = [UTType.utf8PlainText.identifier: "a caption"]
        for items in [[picture, words], [words, picture]] as [[[String: Any]]] {
            composer.text = ""
            _ = composer.takeAttachments()
            UIPasteboard.general.items = items
            field.paste(nil)
            try await attached(1)
            try await until { self.composer.text == "a caption" }
        }
    }

    /// Words sent right after ⌘V must not leave the picture behind.
    func testNothingIsSentWhileAPictureIsStillBeingRead() async throws {
        composer.canAttach = true
        composer.text = "what is wrong here?"
        var sent = 0
        composer.onSend = { _ in sent += 1 }
        let slow = SlowPicture()
        field.onPictures([slow.provider])
        XCTAssertEqual(removes, 1, "its place shows at once")
        field.onReturn(.queue)
        XCTAssertEqual(sent, 0)
        try await until { slow.isAsked }
        slow.finish(Self.png)
        try await attached(1)
        field.onReturn(.queue)
        XCTAssertEqual(sent, 1)
    }

    func testAPictureThatCannotBeReadGivesUpItsPlace() async throws {
        composer.canAttach = true
        composer.text = "words"
        var sent = 0
        composer.onSend = { _ in sent += 1 }
        let slow = SlowPicture()
        field.onPictures([slow.provider])
        try await until { slow.isAsked }
        slow.finish(nil)
        try await until { self.removes == 0 }
        field.onReturn(.queue)
        XCTAssertEqual(sent, 1)
        XCTAssertTrue(uploads.isEmpty)
    }

    func testAPictureRemovedWhileBeingReadStaysRemoved() async throws {
        composer.canAttach = true
        let slow = SlowPicture()
        field.onPictures([slow.provider])
        try await until { slow.isAsked }
        Self.all(OdinButton.self, in: composer).first { $0.accessibilityLabel == "Remove picture" }?.onTap?()
        XCTAssertEqual(removes, 0)
        slow.finish(Self.png)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(removes, 0)
        XCTAssertTrue(uploads.isEmpty)
    }

    // MARK: -

    /// One for each picture in the composer, read or not.
    private var removes: Int { Self.all(OdinButton.self, in: composer).filter { $0.accessibilityLabel == "Remove picture" }.count }

    private static func all<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + all(type, in: $0) }
    }

    private func attached(_ count: Int) async throws {
        try await until { self.composer.attachments.count == count }
    }

    private func until(_ done: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(done(), "text: \(composer.text), attached: \(composer.attachments.count)", line: line)
    }

    private static func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        view as? T ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    private static func picture() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        }
    }

    private static var png: Data { picture().pngData()! }
}

/// A copied picture that arrives only when the test says, as one from the Mac
/// over Universal Clipboard does.
private final class SlowPicture: @unchecked Sendable {
    let provider = NSItemProvider()
    private let lock = NSLock()
    private var answer: ((Data?, Error?) -> Void)?

    init() {
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { [weak self] done in
            self?.lock.withLock { self?.answer = done }
            return nil
        }
    }

    var isAsked: Bool { lock.withLock { answer != nil } }

    func finish(_ data: Data?) {
        lock.withLock { answer }?(data, data == nil ? CocoaError(.fileReadCorruptFile) : nil)
    }
}
