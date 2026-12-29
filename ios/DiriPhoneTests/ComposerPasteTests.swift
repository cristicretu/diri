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

    // MARK: -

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
