@testable import DiriPhone
import SwiftUI
import XCTest

/// The share sheet as it looks, and what it leaves in a message field. Needs a
/// window, so only a simulator can run it. Pictures go where `DIRI_SHOTS_DIR` says.
@MainActor
final class ShareSheetTests: XCTestCase {
    private var root: URL!
    private var window: UIWindow!

    override func setUp() async throws {
        FakeMac.reset()
        FakeMac.features = ["messages", "models", "sendOnce", "upload", "uploadFiles"]
        FakeMac.sessions = [FakeMac.row("s_a", "Send each receipt once"), FakeMac.row("s_b", "Rename every import that still points at the old billing package")]
        FakeMac.on("/api/models") { _, _ in (200, #"{"models":[{"id":"opus","label":"Opus 5.5","provider":"claude"}]}"#) }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sheet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 780))
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
        FakeMac.reset()
        try? FileManager.default.removeItem(at: root)
    }

    private func model(_ content: SharedContent = .init(texts: ["Some words from another app"]), last: ShareCatalog.Target?, paired: Bool = true) async -> ShareModel {
        let box = ShareBox(root: root.appendingPathComponent("share", isDirectory: true))
        var catalog = ShareCatalog()
        catalog.last = last
        catalog.save(box)
        let gateway = Gateway(id: "g", name: "Studio", endpoint: FakeMac.endpoint)
        let model = ShareModel(box: box, gateways: paired ? [gateway] : [], transport: FakeMac.configuration())
        await model.open { box, key in
            for file in content.files where file.isPicture {
                try? Self.picture().jpegData(compressionQuality: 0.9)?.write(to: box.folder(key).appendingPathComponent(file.stored))
            }
            return content
        }
        return model
    }

    private static func picture() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            UIColor.systemOrange.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 120, y: 70, width: 160, height: 160))
        }
    }

    private func draw(_ view: some View, _ name: String) async throws {
        for (style, size) in [(UIUserInterfaceStyle.light, UIContentSizeCategory.large), (.dark, .large), (.light, .accessibilityExtraLarge)] {
            let host = UIHostingController(rootView: view)
            host.overrideUserInterfaceStyle = style
            host.traitOverrides.preferredContentSizeCategory = size
            window.rootViewController = host
            window.isHidden = false
            try await Task.sleep(for: .milliseconds(700)) // the pictures load
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            guard let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] else { continue }
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let file = "\(name)-\(style == .dark ? "dark" : "light")\(size == .large ? "" : "-largetext").png"
            try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
        }
    }

    func testDrawsTheSheet() async throws {
        let chat = ShareCatalog.Target(gateway: "g", chat: "s_a"), folder = ShareCatalog.Target(gateway: "g", folder: "/c/app")
        try await draw(ShareSheet(model: await model(last: nil)) { _ in }, "share-first")
        let mixed = SharedContent(texts: ["Look at this page"], links: [URL(string: "https://example.com/a-long-article-about-receipts")!],
                                  files: [.init(stored: "0.jpg", name: "IMG_1.jpeg", isPicture: true), .init(stored: "1.jpg", name: "IMG_2.jpeg", isPicture: true),
                                          .init(stored: "2.file", name: "Quarterly report, final version 3.pdf", isPicture: false)],
                                  problems: ["holiday.mov is over 12 MB, too large to share."])
        try await draw(ShareSheet(model: await model(mixed, last: chat)) { _ in }, "share-chat")
        let fresh = await model(last: folder)
        XCTAssertEqual(fresh.startsWith, "Opus 5.5, Full access")
        try await draw(ShareSheet(model: fresh) { _ in }, "share-new")
        try await draw(NavigationStack { TargetList(model: fresh, isShown: .constant(true)) }, "share-targets")
        try await draw(ShareSheet(model: await model(last: nil, paired: false)) { _ in }, "share-unpaired")
        FakeMac.fail("/api/health", times: 1, status: 0)
        let sent = await model(last: chat)
        await sent.send()
        try await draw(ShareSheet(model: sent) { _ in }, "share-kept")
    }

    // MARK: - In the message field

    func testSharedFilesWaitInTheField() async throws {
        let composer = ComposerView(kind: .chat)
        composer.frame = CGRect(x: 0, y: 100, width: 402, height: 220)
        composer.canAttach = true
        composer.uploadShared = { "up_\($0.name)" }
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(composer)
        window.isHidden = false
        let pdf = ShareInbox.SharedFile(url: root.appendingPathComponent("0.file"), name: "Quarterly report.pdf", isPicture: false)
        let photo = ShareInbox.SharedFile(url: root.appendingPathComponent("1.jpg"), name: "IMG_1.jpeg", isPicture: true)
        try Data("x".utf8).write(to: pdf.url)
        try Self.picture().jpegData(compressionQuality: 0.9)?.write(to: photo.url)
        composer.addShared([pdf, photo])
        composer.addShared([pdf, photo]) // the page is drawn again and again
        for _ in 0 ..< 60 where composer.attachments.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(composer.attachments, ["up_Quarterly report.pdf", "up_IMG_1.jpeg"])
        if let dir = ProcessInfo.processInfo.environment["DIRI_SHOTS_DIR"] {
            composer.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("share-draft-files.png"))
        }
        XCTAssertEqual(composer.takeAttachments().count, 2)
        XCTAssertEqual(composer.attachments, [])
    }
}
